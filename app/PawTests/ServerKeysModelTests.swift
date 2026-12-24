import XCTest
@testable import Paw

/// What Settings says when the store's server keys can't be read or
/// changed.
@MainActor
final class ServerKeysModelTests: XCTestCase {
    func testAReadThatWorksClearsOnlyAnEarlierReadsProblem() throws {
        let session = try Fixture().model.storeSession
        let serverKeys = try XCTUnwrap(session.syncing, "The fixture store should sync").serverKeys
        XCTAssertNil(serverKeys.problem)
        let file = URL(fileURLWithPath: session.live.stateDir, isDirectory: true).appendingPathComponent("known_hosts")
        let pinned = try Data(contentsOf: file)
        let notText = Data([0xFF, 0xFE])

        try notText.write(to: file)
        serverKeys.read()
        XCTAssertEqual(serverKeys.problem?.title, "Couldn't read the server key")
        try pinned.write(to: file)
        serverKeys.read()
        XCTAssertNil(serverKeys.problem)
        XCTAssertEqual(serverKeys.keys?.keys.isEmpty, false)

        try notText.write(to: file)
        serverKeys.forget()
        try pinned.write(to: file)
        serverKeys.read()
        XCTAssertEqual(serverKeys.problem?.title, "The server key wasn't forgotten", "Still true once the keys are read")
    }
}
