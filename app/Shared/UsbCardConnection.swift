import CryptoTokenKit
import Foundation

/// Talks to a YubiKey plugged into the USB-C port, through the system's
/// smart card support. One instance holds one exclusive session with the key.
final class UsbCardConnection: CardConnection, @unchecked Sendable {
    enum Failure: LocalizedError {
        case unavailable
        case noKey
        case sessionRefused(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .unavailable: return "This device has no smart card support."
            case .noKey: return "No key is plugged in."
            case .sessionRefused(let why): return "The key did not open a session: \(why)"
            case .timedOut(let what): return "Timed out waiting for \(what)."
            }
        }
    }

    private let card: TKSmartCard

    /// Opens a session with the first key found. Blocks; call off the main thread.
    init() throws {
        guard let manager = TKSmartCardSlotManager.default else { throw Failure.unavailable }
        guard let name = manager.slotNames.first else { throw Failure.noKey }

        var slot: TKSmartCardSlot?
        let gotSlot = DispatchSemaphore(value: 0)
        manager.getSlot(withName: name) { found in
            slot = found
            gotSlot.signal()
        }
        guard gotSlot.wait(timeout: .now() + 5) == .success else {
            throw Failure.timedOut("the card reader")
        }
        guard let slot, let card = Self.card(in: slot) else { throw Failure.noKey }

        // Another process holding the key makes this queue; give up instead.
        let request = SessionRequest()
        card.beginSession { success, error in
            // A grant after paw gave up would hold the key for an object
            // nobody has, and every later session would wait behind it
            // until the key was unplugged.
            if !request.answered(success, error), success {
                card.endSession()
            }
        }
        guard let answer = request.wait(seconds: 10) else {
            throw Failure.timedOut("a session with the key")
        }
        guard answer.opened else {
            throw Failure.sessionRefused(answer.error?.localizedDescription ?? "unknown")
        }

        self.card = card
    }

    /// The slot's card, once it can be used. A key just plugged in, or
    /// woken with the iPhone, is probed for a moment first.
    private static func card(in slot: TKSmartCardSlot) -> TKSmartCard? {
        let deadline = Date().addingTimeInterval(3)
        while true {
            if let card = slot.makeSmartCard() { return card }
            guard slot.state != .missing, Date() < deadline else { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    deinit {
        card.endSession()
    }

    func transmit(apdu: Data) throws -> Data {
        // Waits up to 40 seconds: never on the main thread.
        assert(!Thread.isMainThread, "card traffic on the main thread")
        var response: Data?
        var failure: Error?
        let done = DispatchSemaphore(value: 0)
        card.transmit(apdu) { data, error in
            response = data
            failure = error
            done.signal()
        }
        // A decrypt waits for the touch, so allow well over the key's own timeout.
        guard done.wait(timeout: .now() + 40) == .success else {
            throw ConnectionError.Failed(message: "Timed out waiting for the key.")
        }
        guard let response else {
            throw ConnectionError.Failed(
                message: failure?.localizedDescription ?? "The key sent no response.")
        }
        return response
    }
}

/// One `beginSession` call: its answer, or that paw stopped waiting for it.
private final class SessionRequest: @unchecked Sendable {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var answer: (opened: Bool, error: Error?)?
    private var abandoned = false

    /// The system's answer. False when the wait already gave up.
    func answered(_ success: Bool, _ error: Error?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !abandoned else { return false }
        answer = (success, error)
        done.signal()
        return true
    }

    /// The answer, or `nil` after `seconds`; then a later answer is refused.
    func wait(seconds: Double) -> (opened: Bool, error: Error?)? {
        _ = done.wait(timeout: .now() + seconds)
        lock.lock()
        defer { lock.unlock() }
        if answer == nil {
            abandoned = true
        }
        return answer
    }
}
