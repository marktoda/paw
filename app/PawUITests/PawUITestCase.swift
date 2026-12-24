import XCTest

/// What every UI test class shares: launching, finding elements, waiting on
/// conditions, the key sheet and the simulated hardware.
///
/// Waits are on conditions, never on time. Nothing here reads a label once
/// and compares it: a label read mid-update is how a slow machine makes a
/// test fail that a fast one passes. Negative checks ("nothing opened")
/// come after `waitForKeyTasksToEnd()`, the app's own signal that every key
/// task it started has finished, so they cannot pass vacuously.
///
/// Waits poll every fraction of a second (`waitUntil`) rather than use
/// `waitForExistence` or `XCTWaiter`: those first look a full second after
/// they start, even when the element is already there, which was a fifth
/// of every test's time.
class PawUITestCase: XCTestCase {
    var app: XCUIApplication!

    /// Launches paw with UIKit's animations off (`-pawNoAnimations 1`), so
    /// a push, sheet or menu is finished as soon as it starts and nothing
    /// waits for it to settle. A test about an animation sets
    /// `realAnimations` before launching.
    final class TestApp: XCUIApplication {
        var realAnimations = false

        override func launch() {
            if !realAnimations && !launchArguments.contains("-pawNoAnimations") {
                launchArguments += ["-pawNoAnimations", "1"]
            }
            super.launch()
        }
    }

    static let pin = "123456"
    static let githubPassword = "tidal-Quartz-88-ferns"
    /// The simulated key's touch timeout in tests that are not about it:
    /// far longer than any slow machine needs to tap "touch". A test about
    /// the timeout ends the wait with `timeOutTheTouch()`.
    static let touchTimeoutMs = 120_000
    /// The longest a step may take on a slow CI machine.
    static let patience: TimeInterval = 30

    override func setUp() {
        continueAfterFailure = false
        app = TestApp()
    }

    override func tearDown() {
        // Every test leaves a picture of where it ended, pass or fail.
        snapshot("end")
    }

    // MARK: Launching

    /// The simulated key's arguments: PIN, a touch for every use, a long timeout.
    func keyArguments(touchTimeoutMs: Int = PawUITestCase.touchTimeoutMs) -> [String] {
        [
            "-pawSimPin", Self.pin,
            "-pawSimTouch", "1",
            "-pawSimTouchTimeoutMs", String(touchTimeoutMs),
        ]
    }

    /// The app on the fixture store (`-pawFixture 1`), at Home.
    func launchFixture(appearance: String = "light", touchTimeoutMs: Int = PawUITestCase.touchTimeoutMs,
                       extra: [String] = []) {
        app.launchArguments = ["-pawFixture", "1", "-pawAppearance", appearance]
            + keyArguments(touchTimeoutMs: touchTimeoutMs) + extra
        app.launch()
        expect("home-title", timeout: Self.patience)
    }

    /// First-run setup (`-pawSetup 1`) against the simulated git host.
    /// `keep` keeps what earlier launches set up; otherwise setup starts
    /// from nothing.
    func launchSetup(appearance: String = "light", keep: Bool = false, extra: [String] = []) {
        app.launchArguments = ["-pawSetup", "1", "-pawAppearance", appearance] + keyArguments()
            + (keep ? ["-pawSetupKeep", "1"] : []) + extra
        app.launch()
    }

    /// The AutoFill provider's screens, hosted in the app by the debug
    /// harness: `arguments` say what is asked of it (`-pawHostProvider`,
    /// `-pawHostProviderEntry`).
    func launchProvider(_ arguments: [String], appearance: String = "light") {
        app.launchArguments = ["-pawAppearance", appearance] + keyArguments() + arguments
        app.launch()
    }

    // MARK: Waiting

    /// Checks `condition` now, then again every 0.05 s to 0.5 s until it
    /// holds or `timeout` has passed; it is always checked once more at the
    /// end. Each check of an element asks the app for its accessibility
    /// tree, which takes about half a second on a CI runner, so the checks
    /// themselves set the pace.
    @discardableResult
    func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var pause: TimeInterval = 0.05
        while true {
            if condition() { return true }
            let now = Date()
            if now >= deadline { return false }
            RunLoop.current.run(until: min(deadline, now.addingTimeInterval(pause)))
            pause = min(pause * 2, 0.5)
        }
    }

    /// `waitForExistence` without its one-second first look.
    func waitToExist(_ found: XCUIElement, timeout: TimeInterval) -> Bool {
        waitUntil(timeout: timeout) { found.exists }
    }

    // MARK: Finding

    func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(self.name.split(separator: " ").last?.dropLast() ?? "test")-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @discardableResult
    func expect(_ identifier: String, timeout: TimeInterval = PawUITestCase.patience,
                file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let found = element(identifier)
        XCTAssertTrue(waitToExist(found, timeout: timeout),
                      "\"\(identifier)\" should be on screen", file: file, line: line)
        return found
    }

    func expectGone(_ identifier: String, timeout: TimeInterval = PawUITestCase.patience,
                    file: StaticString = #filePath, line: UInt = #line) {
        wait(for: "exists == false", on: element(identifier), timeout: timeout,
             "\"\(identifier)\" should have gone", file: file, line: line)
    }

    /// Not on screen now. Only meaningful once whatever could put it there
    /// has finished: see `waitForKeyTasksToEnd()`.
    func expectAbsent(_ identifier: String, _ why: String,
                      file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(element(identifier).exists, why, file: file, line: line)
    }

    /// Waits until the element's label contains `text`.
    func expectLabel(_ identifier: String, contains text: String, timeout: TimeInterval = PawUITestCase.patience,
                     file: StaticString = #filePath, line: UInt = #line) {
        let found = expect(identifier, timeout: timeout, file: file, line: line)
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        if !waitUntil(timeout: timeout, { predicate.evaluate(with: found) }) {
            XCTFail("\"\(identifier)\" should say \"\(text)\", it said \"\(found.label)\"", file: file, line: line)
        }
    }

    /// Waits until the element's label or value contains `text`.
    func expectText(_ identifier: String, contains text: String, timeout: TimeInterval = PawUITestCase.patience,
                    file: StaticString = #filePath, line: UInt = #line) {
        let found = expect(identifier, timeout: timeout, file: file, line: line)
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        if !waitUntil(timeout: timeout, { predicate.evaluate(with: found) }) {
            XCTFail("\"\(identifier)\" should say \"\(text)\", it said \"\(found.label)\" \(String(describing: found.value))",
                    file: file, line: line)
        }
    }

    /// Waits until the element's value is exactly `value`.
    func expectValue(_ identifier: String, _ value: String, timeout: TimeInterval = PawUITestCase.patience,
                     file: StaticString = #filePath, line: UInt = #line) {
        let found = expect(identifier, timeout: timeout, file: file, line: line)
        let predicate = NSPredicate(format: "value == %@", value)
        if !waitUntil(timeout: timeout, { predicate.evaluate(with: found) }) {
            XCTFail("\"\(identifier)\" should be \"\(value)\", it was \"\(found.value ?? "nil")\"",
                    file: file, line: line)
        }
    }

    func expectEnabled(_ identifier: String, _ enabled: Bool,
                       file: StaticString = #filePath, line: UInt = #line) {
        let found = expect(identifier, file: file, line: line)
        wait(for: "enabled == \(enabled ? "true" : "false")", on: found, timeout: Self.patience,
             "\"\(identifier)\" should be \(enabled ? "enabled" : "disabled")", file: file, line: line)
    }

    func wait(for predicate: String, on object: XCUIElement, timeout: TimeInterval, _ message: String,
              file: StaticString = #filePath, line: UInt = #line) {
        let condition = NSPredicate(format: predicate)
        if !waitUntil(timeout: timeout, { condition.evaluate(with: object) }) {
            XCTFail(message, file: file, line: line)
        }
    }

    // MARK: Moving

    /// Scrolls until the element can be tapped and is not under the keyboard.
    /// `screen` is an element of the screen it is on: right after a tap
    /// that brings that screen up, it is waited for first, so that no swipe
    /// lands on the screen underneath (or pulls the new sheet shut) while
    /// the new one is still coming.
    @discardableResult
    func scrollTo(_ identifier: String, on screen: String? = nil,
                  file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        if let screen {
            expect(screen, file: file, line: line)
        }
        let found = element(identifier)
        // A list builds its rows lazily: one far down doesn't exist until
        // scrolled to. Give it a moment to appear, then go looking. Each
        // look at an element costs about half a second on CI, so none is
        // repeated: `exists` is known from the wait, then from each swipe.
        var exists = waitToExist(found, timeout: 5)
        // A swipe up can fling a long list past the row, which then no
        // longer exists: past one that was there before the swipe, or one in
        // the middle never seen. For the first, come back up slowly at once.
        // For the second, go on to the foot of the list first (six swipes
        // reach it in every screen; a row near the foot must not be given
        // up on early), then come back up slowly, a screen at a time. Never
        // a swipe down before a swipe up: on a list at its top, that pulls
        // a sheet shut.
        var flungPast = false
        var swipedUp = false
        var swipes = 0
        while !(exists && found.isHittable && !underKeyboard(found)) && swipes < 12 {
            // A coasting list can drop a lazy row between two looks: read
            // its frame from a snapshot, which says "gone" instead of failing.
            if swipedUp && exists, let top = (try? found.snapshot())?.frame.maxY, top < app.frame.height * 0.2 {
                flungPast = false
                app.swipeDown()
            } else if swipedUp && !exists && (flungPast || swipes >= 6) {
                app.swipeDown(velocity: .slow)
            } else {
                flungPast = exists
                swipedUp = true
                app.swipeUp()
            }
            swipes += 1
            exists = found.exists
        }
        if !exists {
            exists = waitToExist(found, timeout: Self.patience)
        }
        XCTAssertTrue(exists, "\"\(identifier)\" should be on screen", file: file, line: line)
        if swipes > 0 {
            // A row that stopped under the navigation bar counts as hittable,
            // but a tap there lands on the bar: bring it down a little.
            if waitUntilStill(found).minY < app.frame.height * 0.16 {
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                from.press(forDuration: 0.05, thenDragTo: to)
                waitUntilStill(found)
            }
        }
        return found
    }

    /// A swipe leaves the list coasting, and a tap on a coasting list only
    /// stops it: wait until the element is in the same place twice running.
    /// Returns where it stopped.
    @discardableResult
    func waitUntilStill(_ found: XCUIElement) -> CGRect {
        var last = found.frame
        for _ in 0..<20 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            let now = found.frame
            if now == last { return now }
            last = now
        }
        return last
    }

    /// The keyboard covers it, though it counts as hittable.
    func underKeyboard(_ found: XCUIElement) -> Bool {
        let keyboard = app.keyboards.firstMatch
        return keyboard.exists && found.frame.maxY > keyboard.frame.minY
    }

    func tap(_ identifier: String, on screen: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        scrollTo(identifier, on: screen, file: file, line: line).tap()
    }

    /// Taps a button that takes its own screen away, again if the screen
    /// stays: a tap that lands while the screen before it is still going
    /// (a search's keyboard leaving) can be lost, and the button is then
    /// still there. A second tap can't do twice what one did: the button is
    /// gone once the first counts.
    func tapUntilGone(_ identifier: String, on screen: String? = nil,
                      file: StaticString = #filePath, line: UInt = #line) {
        let found = scrollTo(identifier, on: screen, file: file, line: line)
        for _ in 0..<3 {
            found.tap()
            if waitUntil(timeout: 5, { !found.exists }) { return }
        }
        XCTFail("\"\(identifier)\" should have gone once tapped", file: file, line: line)
    }

    /// Taps an element found some other way than by identifier alone (a
    /// menu item, a button of a given type, one inside a row) once it is
    /// there and can be tapped. No scrolling.
    func tapWhenHittable(_ found: XCUIElement, _ what: String,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitUntil(timeout: Self.patience) { found.exists && found.isHittable },
                      "\(what) should be on screen and tappable", file: file, line: line)
        found.tap()
    }

    /// Waits until the element has gone, and fails with `message` otherwise.
    func expectGone(_ found: XCUIElement, _ message: String, timeout: TimeInterval = PawUITestCase.patience,
                    file: StaticString = #filePath, line: UInt = #line) {
        wait(for: "exists == false", on: found, timeout: timeout, message, file: file, line: line)
    }

    func goBack() {
        let back = app.navigationBars.buttons["BackButton"]
        if back.exists {
            back.tap()
        } else {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
    }

    /// paw to the background and back. With `-pawSimAwayMs` the simulated
    /// clock moves on while it is away.
    func backgroundAndReturn() {
        // The Home button press is now and then lost on a busy simulator:
        // press again until paw has left the foreground.
        for _ in 0..<3 where app.state == .runningForeground {
            XCUIDevice.shared.press(.home)
            let deadline = Date().addingTimeInterval(10)
            while app.state == .runningForeground && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            }
        }
        XCTAssertNotEqual(app.state, .runningForeground, "paw should have gone to the background")
        app.activate()
        XCTAssertTrue(waitUntil(timeout: Self.patience) { app.state == .runningForeground }, "paw should be back")
    }

    // MARK: Typing

    /// Types into a form field, replacing what is there.
    func type(_ text: String, into identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = scrollTo(identifier, file: file, line: line)
        focus(field, file: file, line: line)
        let current = (field.value as? String) ?? ""
        let placeholder = field.placeholderValue ?? ""
        if !current.isEmpty && current != placeholder {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        if !text.isEmpty {
            // The form can redraw and take the keyboard away between the tap
            // and the typing; typing then fails outright, so take it back.
            if !hasFocus(field) { focus(field, file: file, line: line) }
            field.typeText(text)
        }
    }

    /// Types into the search field of the list on screen.
    func search(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = app.searchFields.firstMatch
        XCTAssertTrue(waitToExist(field, timeout: Self.patience), "The list should have a search field",
                      file: file, line: line)
        focus(field, file: file, line: line)
        field.typeText(text)
    }

    /// Whether the field has the keyboard now.
    func hasFocus(_ field: XCUIElement) -> Bool {
        (field.value(forKey: "hasKeyboardFocus") as? Bool) == true
    }

    /// Taps the field until it has the keyboard.
    func focus(_ field: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<3 {
            field.tap()
            if waitUntil(timeout: 5, { hasFocus(field) }) { return }
        }
        XCTFail("The field should take the keyboard", file: file, line: line)
    }

    // MARK: The entry form

    /// Picks the form's folder from its menu.
    func chooseFolder(_ folder: String, file: StaticString = #filePath, line: UInt = #line) {
        // The first tap on the menu can be spent on putting the keyboard away.
        let item = app.buttons[folder].firstMatch
        for _ in 0..<3 where !item.exists {
            tap("form-folder", file: file, line: line)
            if waitUntil(timeout: 5, { item.exists }) { break }
        }
        tapWhenHittable(item, "The folder menu's \(folder)", file: file, line: line)
        expectValue("form-folder", folder, file: file, line: line)
    }

    /// From Home or a folder: a new entry with a typed password, saved
    /// without the key. `folder` is "" for the form's own.
    func addEntry(_ name: String, folder: String, file: StaticString = #filePath, line: UInt = #line) {
        tap("add-button", file: file, line: line)
        expect("form-name", file: file, line: line)
        type(name, into: "form-name", file: file, line: line)
        if !folder.isEmpty {
            chooseFolder(folder, file: file, line: line)
        }
        type("Typed-pass-42", into: "form-password", file: file, line: line)
        expectEnabled("form-save", true, file: file, line: line)
        tap("form-save", file: file, line: line)
        expectGone("form-save", file: file, line: line)
        expectNoKeySheet(file: file, line: line)
        expectLabel("sim-last-app-toast", contains: "Saved. Not sent yet.", file: file, line: line)
    }

    /// Nothing was asked of the key by a save.
    func expectNoKeySheet(file: StaticString = #filePath, line: UInt = #line) {
        expectAbsent("key-sheet-purpose", "Saving should never ask for the key", file: file, line: line)
        expectAbsent("pin-field", "Saving should never ask for the PIN", file: file, line: line)
    }

    // MARK: The key sheet

    /// The PIN field, waited for.
    @discardableResult
    func pinField(file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let field = element("pin-field")
        XCTAssertTrue(waitToExist(field, timeout: Self.patience), "The key sheet should ask for the PIN",
                      file: file, line: line)
        return field
    }

    /// Types `pin` into the PIN field once it has the keyboard, checks that
    /// every character arrived (the field shows one dot per character),
    /// and sends it with the return key, which cannot miss the way a tap on
    /// Continue can while the sheet is still resizing. `send: false` leaves
    /// it typed.
    func enterPin(_ pin: String, send: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        let field = pinField(file: file, line: line)
        for _ in 0..<3 {
            focus(field, file: file, line: line)
            clear(field)
            field.typeText(pin)
            guard typedLength(field) == pin.count else { continue }
            // The field can lose the keyboard while the sheet redraws;
            // the return key then has nowhere to go, so check first and
            // type the PIN again if it went.
            if !send { return }
            if hasFocus(field) {
                field.typeText("\n")
                return
            }
        }
        XCTAssertEqual(typedLength(field), pin.count, "Every character of the PIN should have arrived",
                       file: file, line: line)
        XCTFail("The PIN field kept losing the keyboard", file: file, line: line)
    }

    /// How many characters the PIN field holds: it shows dots, or the PIN
    /// itself once Show is on; empty shows the placeholder.
    private func typedLength(_ field: XCUIElement) -> Int {
        guard let value = field.value as? String, value != "Key PIN" else { return 0 }
        return value.count
    }

    private func clear(_ field: XCUIElement) {
        let count = typedLength(field)
        if count > 0 {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: count))
        }
    }

    /// A simulator control drawn below the key sheet's own buttons.
    func tapSimulated(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[identifier]
        XCTAssertTrue(waitToExist(button, timeout: Self.patience), "\"\(identifier)\" should be on screen",
                      file: file, line: line)
        button.tap()
    }

    /// The touch prompt is up: the simulated finger goes on the key.
    func touchTheKey(file: StaticString = #filePath, line: UInt = #line) {
        expect("touch-prompt", file: file, line: line)
        tapSimulated("simulated-touch", file: file, line: line)
    }

    /// The key's touch timeout runs out now, from the sheet's simulator control.
    func timeOutTheTouch(file: StaticString = #filePath, line: UInt = #line) {
        expect("touch-prompt", file: file, line: line)
        tapSimulated("simulated-touch-timeout", file: file, line: line)
    }

    /// The key sheet for `purpose` is up: types the PIN if `pin`, touches the key
    /// each time it waits for a touch, and waits for the sheet to finish.
    /// Without `pin`, fails if the PIN is asked for.
    func passKeySheet(purpose: String, pin: Bool, file: StaticString = #filePath, line: UInt = #line) {
        expectLabel("key-sheet-purpose", contains: purpose, file: file, line: line)
        if pin {
            enterPin(Self.pin, file: file, line: line)
            expectGone("pin-field", file: file, line: line)
        }
        let touch = element("touch-prompt")
        let sheet = element("key-sheet-purpose")
        let field = element("pin-field")
        for _ in 0..<3 {
            var asked = "nothing"
            let settled = waitUntil(timeout: 45) {
                if touch.exists {
                    asked = "touch"
                } else if !sheet.exists {
                    asked = "finished"
                } else if field.exists {
                    asked = "pin"
                }
                return asked != "nothing"
            }
            guard settled else {
                return XCTFail("The key sheet neither asked for anything nor finished", file: file, line: line)
            }
            switch asked {
            case "touch":
                tapSimulated("simulated-touch", file: file, line: line)
                expectGone("touch-prompt", file: file, line: line)
            case "pin":
                return XCTFail("The PIN should still be held", file: file, line: line)
            default:
                return
            }
        }
        expectGone("key-sheet-purpose", file: file, line: line)
    }

    /// Waits until every key task the app started has ended, including any
    /// the sheet let go of (Cancel, Lock now), as the app's debug element
    /// `sim-key-tasks` reports. Only then does "nothing opened" mean anything.
    func waitForKeyTasksToEnd(file: StaticString = #filePath, line: UInt = #line) {
        let tasks = element("sim-key-tasks")
        XCTAssertTrue(waitToExist(tasks, timeout: Self.patience), "The app should report its key tasks",
                      file: file, line: line)
        wait(for: "value == '0'", on: tasks, timeout: Self.patience,
             "Every key task should have ended, \(String(describing: tasks.value)) still running",
             file: file, line: line)
    }

    // MARK: Settings and the simulator's controls there

    func openSettings() {
        tap("settings-button")
        expect("settings-lock-now")
    }

    func closeSettings() {
        app.buttons["settings-done"].tap()
        expectGone("settings-done")
    }

    /// Opens the Simulator row at the foot of Settings or the sync sheet:
    /// its controls are closed until it is tapped.
    func showSimulatorControls(file: StaticString = #filePath, line: UInt = #line) {
        let row = scrollTo("sim-controls", file: file, line: line)
        // A tap while a row above is still settling can miss: tap until open.
        for _ in 0..<3 where (row.value as? String) != "shown" {
            tap("sim-controls", file: file, line: line)
            if waitUntil(timeout: 2, { (row.value as? String) == "shown" }) { break }
        }
        XCTAssertEqual(row.value as? String, "shown", "The simulator controls should open", file: file, line: line)
    }

    /// Taps a control in Settings' Simulator section, then closes Settings.
    func inSettings(tapping identifiers: String...) {
        openSettings()
        showSimulatorControls()
        for identifier in identifiers {
            tap(identifier)
        }
        closeSettings()
    }

    /// What paw's pasteboard holds now, read inside the app (no paste prompt).
    func pasteboardContents(file: StaticString = #filePath, line: UInt = #line) -> String {
        openSettings()
        showSimulatorControls(file: file, line: line)
        tap("sim-read-pasteboard", file: file, line: line)
        let shown = scrollTo("sim-pasteboard-value", file: file, line: line)
        let value = (shown.value as? String) ?? ""
        closeSettings()
        return value
    }

    /// A line of Settings › Key diagnostics' key log that contains `text`,
    /// scrolled down to: the list builds its rows lazily. The log is newest
    /// first and this only scrolls down, so look for newer lines first.
    func keyLogLine(containing text: String) -> XCUIElement {
        let found = app.staticTexts.matching(
            NSPredicate(format: "identifier == 'key-log-line' AND label CONTAINS %@", text)).firstMatch
        var swipes = 0
        while !waitToExist(found, timeout: 2) && swipes < 6 {
            app.swipeUp()
            swipes += 1
        }
        return found
    }

    // MARK: Opening an entry

    /// From Home: the web folder, then github.com with PIN and touch.
    func openGitHubWithKey() {
        tap("folder-web")
        openWithKey("github.com")
    }

    /// Opens `name` in the folder on screen with the PIN and a touch.
    func openWithKey(_ name: String) {
        tap("entry-\(name)")
        expectLabel("key-sheet-purpose", contains: "Open \(name)")
        enterPin(Self.pin)
        touchTheKey()
        expectLabel("entry-title", contains: name)
        expectGone("key-sheet-purpose")
    }

    /// The identifier of an entry's row in the AutoFill provider's list.
    func row(_ path: String) -> String {
        "autofill-entry-\(path)"
    }
}

/// The walk through setup, a screen at a time. Each step waits for the
/// screen it starts on and ends on the next. `shots` takes a picture of each.
extension PawUITestCase {
    /// Welcome to Home: the simulated host's address, its key trusted, the
    /// PIN once, two touches.
    func setUpStore(shots: Bool = false) {
        setupToAddress(shots: shots)
        setupToDownload(shots: shots)
        setupFromDownload(shots: shots)
    }

    /// Welcome, "Your key", then the address screen.
    func setupToAddress(shots: Bool = false) {
        expect("setup-welcome")
        if shots { snapshot("welcome") }
        tap("setup-start")
        expect("setup-your-key")
        expectText("key-serial", contains: "serial")
        if shots { snapshot("your-key") }
        tapUntilGone("key-continue")
        expect("repo-address")
    }

    /// Types the simulated host's address and trusts its key.
    func setupToDownload(shots: Bool = false) {
        tap("simulated-address")
        expectText("address-reading", contains: "Connects to 127.0.0.1 as git")
        if shots { snapshot("address") }
        tap("address-connect")
        setupTrustHost(shots: shots)
    }

    /// The host's fingerprint, trusted.
    func setupTrustHost(shots: Bool = false) {
        expect("setup-confirm-host")
        expect("host-fingerprint")
        if shots { snapshot("confirm-host") }
        tap("host-trust")
        expect("setup-download")
        if shots { snapshot("download") }
    }

    /// The download, the key check and Done, to Home.
    func setupFromDownload(shots: Bool = false) {
        setupDownload(shots: shots)
        setupCheck(shots: shots)
        expectText("done-count", contains: "29 passwords")
        if shots { snapshot("done") }
        tap("done-open")
        expect("home-title")
    }

    /// Download: the PIN once, a touch for the login.
    func setupDownload(shots: Bool = false) {
        tap("download-start")
        enterPin(Self.pin)
        expect("touch-prompt")
        if shots { snapshot("download-touch") }
        tapSimulated("simulated-touch")
        if shots {
            // What follows the touch: the clone with its progress ("412 of
            // 1,240 · 1.2 MB"), or Done if the fixture has already arrived.
            snapshot("download-progress")
        }
        expect("setup-check", timeout: 60)
    }

    /// The key check: no PIN (it is held), one touch.
    func setupCheck(shots: Bool = false) {
        if shots { snapshot("check") }
        tap("check-start")
        expect("touch-prompt")
        expectAbsent("pin-field", "The PIN typed for the download should still be held")
        touchTheKey()
        expect("setup-done", timeout: 60)
    }

    // MARK: Through the simulated GitHub (`-pawSimGitHub`)

    /// The repository the simulated GitHub serves the store as.
    static let githubStore = "github-repo-mira/password-store"

    /// Welcome to Home, the store chosen from GitHub.
    func setUpThroughGitHub() {
        setupToAddress()
        openGitHubPicker()
        authoriseOnGitHub()
        tap(Self.githubStore)
        setupTrustHost()
        setupFromDownload()
    }

    /// "Choose from GitHub": the code shows.
    func openGitHubPicker() {
        tap("address-github")
        expectText("github-code", contains: "WDJB-MJHT")
        expect("github-waiting")
    }

    /// The person enters the code on GitHub: the list follows.
    func authoriseOnGitHub() {
        tap("sim-github-authorise")
        expect("github-repositories")
    }
}
