import XCTest
@testable import Paw

/// "Set up again" when the store can't be opened says what it would lose,
/// and never that nothing will be lost when the changes can't be counted.
/// Removing the store fails only if its files are still there.
@MainActor
final class StoreProblemTests: XCTestCase {
    func testAQueueThatCantBeReadMayLoseChanges() throws {
        let fixture = try Fixture()
        let session = fixture.model.storeSession
        let stateDir = URL(fileURLWithPath: session.live.stateDir, isDirectory: true)
        let repo = URL(fileURLWithPath: session.live.repoDir, isDirectory: true)
        let nothingLost = removeStoreWarning(unpushed: 0)

        XCTAssertEqual(StoreRootModel.unpushed(stateDir: stateDir), 0)

        try FileManager.default.removeItem(at: repo.appendingPathComponent(".git", isDirectory: true))
        let unpushed = StoreRootModel.unpushed(stateDir: stateDir)
        XCTAssertNil(unpushed, "A queue that can't be read is not an empty one")
        XCTAssertEqual(removeStoreWarning(unpushed: unpushed), nothingLost + " Changes not sent yet may be lost.")
    }

    func testNoStoreFolderCountsNothing() {
        XCTAssertNil(StoreRootModel.unpushed(stateDir: nil))
    }

    func testAKeychainThatRefusesDoesNotStopTheStoreBeingRemoved() throws {
        let location = try storeOnDisk()
        try StoreWipe.wipe(location, keyPort: nil, resetKeychain: { throw KeychainRefused() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.stateDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.copiesDir.path))
    }

    func testFilesThatCantBeDeletedAreTheReasonGiven() throws {
        let location = try storeOnDisk()
        try setPermissions(0o555, location.root)
        defer { try? setPermissions(0o755, location.root) }
        XCTAssertThrowsError(try StoreWipe.wipe(location, keyPort: nil, resetKeychain: { throw KeychainRefused() })) {
            XCTAssertFalse($0 is KeychainRefused, "The files kept the store here, not the keychain")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: location.stateDir.path))
    }

    private struct KeychainRefused: Error {}

    private func storeOnDisk() throws -> StoreLocation {
        let location = StoreLocation(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("paw-wipe-\(UUID().uuidString)", isDirectory: true))
        for folder in [location.stateDir, location.copiesDir] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return location
    }

    private func setPermissions(_ mode: Int, _ folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder.path)
    }
}
