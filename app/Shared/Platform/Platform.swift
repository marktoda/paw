import CryptoTokenKit
import Foundation

/// The hardware one paw process runs on: where the key comes from, the
/// clock, the Face ID keystore, the iPhone's lock, and the process's name
/// in the key log. There are two: the device's, and in the simulator's
/// debug builds a simulated one. Each process entry point (the app's
/// launch, the extension's request, the fixture and the AutoFill harness)
/// picks one and hands it down; nothing below an entry point picks either.
struct Platform {
    let process: StoreProcess
    let keys: any KeyConnector
    /// The copies' clock, the key port's and the clipboard's.
    let clock: Clock
    /// How long the system keeps a password paw copied, where it is not
    /// as long as paw does (`Clipboard`): the simulator's UI tests read the
    /// pasteboard after that and check paw's own time on `clock` instead.
    let pasteboardLifetime: TimeInterval?
    private let makeCopies: (_ dir: String) -> CopyCache?
    private let wipeKeychain: () throws -> Void
    private let lockedOut: @MainActor () -> Error?

    private init(
        process: StoreProcess, keys: any KeyConnector, clock: Clock, copies: @escaping (_ dir: String) -> CopyCache?,
        resetKeychain: @escaping () throws -> Void, lockedOut: @escaping @MainActor () -> Error?,
        pasteboardLifetime: TimeInterval? = nil
    ) {
        self.process = process
        self.keys = keys
        self.clock = clock
        self.pasteboardLifetime = pasteboardLifetime
        makeCopies = copies
        wipeKeychain = resetKeychain
        self.lockedOut = lockedOut
    }

    /// The phone: the key on the USB-C port, the system's clocks, and the
    /// Face ID copies sealed by the Secure Enclave.
    static func device(_ process: StoreProcess) -> Platform {
        let clock = SystemClock()
        return Platform(
            process: process, keys: UsbKeyConnector(), clock: clock,
            copies: { dir in CopyCache(dir: dir, keystore: EnclaveKeystore(), clock: clock) },
            resetKeychain: { try EnclaveKeystore().deleteCopyKeys() },
            lockedOut: { nil })
    }

    #if DEBUG && targetEnvironment(simulator)
    /// `lockedOut` is the simulated iPhone's lock: while it is locked,
    /// what reading the store's files throws.
    static func simulated(
        _ process: StoreProcess, keys: SimulatedKeyConnector, clock: Clock, keystore: DeviceKeystore?,
        lockedOut: @escaping @MainActor () -> Error? = { nil }, pasteboardLifetime: TimeInterval? = nil
    ) -> Platform {
        Platform(
            process: process, keys: keys, clock: clock,
            copies: { dir in keystore.map { CopyCache(dir: dir, keystore: $0, clock: clock) } },
            resetKeychain: { try keystore?.reset() }, lockedOut: lockedOut, pasteboardLifetime: pasteboardLifetime)
    }
    #endif

    /// What reading the store's protected files throws now although the
    /// files themselves would be read: the simulated iPhone's lock. Always
    /// `nil` on a device, where the system itself refuses them while the
    /// iPhone is locked.
    @MainActor func protectedDataRefusal() -> Error? {
        lockedOut()
    }

    /// The Face ID copies kept in `dir`; `nil` where this platform keeps
    /// none, and then every open uses the key.
    func copies(in dir: URL) -> CopyCache? {
        makeCopies(dir.path)
    }

    /// A key port on this platform's clock. With `keyLog`, it writes this
    /// process's half of the key log in that state directory from before
    /// the key is first read.
    func keyPort(keyLog stateDir: String?) -> KeyPort {
        let port = KeyPort(clock: clock)
        if let stateDir {
            port.setKeyLog(stateDir: stateDir, process: process.rawValue)
        }
        return port
    }

    /// Deletes the Face ID copies' keychain items (the seal key, the index
    /// key and the enrolment marker), whatever Lock now managed and even
    /// with no Face ID copies on this iPhone.
    func resetKeychain() throws {
        try wipeKeychain()
    }
}

/// Where the key comes from: the YubiKey on the USB-C port, or a simulated
/// key.
protocol KeyConnector: Sendable {
    /// The readers there are now, by name, for Key diagnostics.
    var readerNames: [String] { get }

    /// A connection to the key that is in, for its session
    /// (`KeyPort.pluggedIn`). Blocks: call it off the main thread.
    func connect() throws -> CardConnection

    /// Follows whether a key is in: `changed` hears it now and on every
    /// change, and again when a key that is in becomes readable. It
    /// follows for as long as what it returns is kept; `nil` where this
    /// device can't use USB keys at all.
    @MainActor func follow(_ changed: @escaping @MainActor (_ present: Bool) -> Void) -> AnyObject?
}

/// The YubiKey on the USB-C port, through the system's smart card support.
struct UsbKeyConnector: KeyConnector {
    var readerNames: [String] {
        TKSmartCardSlotManager.default?.slotNames ?? []
    }

    func connect() throws -> CardConnection {
        try UsbCardConnection()
    }

    @MainActor func follow(_ changed: @escaping @MainActor (Bool) -> Void) -> AnyObject? {
        guard let manager = TKSmartCardSlotManager.default else { return nil }
        return ReaderWatch(manager: manager, changed: changed)
    }
}

/// Unverified on hardware. A reader appearing plugs in and the list
/// emptying unplugs. The first reader's card is followed too, from its
/// state now: a card that stops being usable while its reader stays (the
/// key reset, or slept with the iPhone) unplugs, ending a session the key
/// no longer answers, and one becoming usable plugs in again. That is what
/// pulling the key out and putting it back did by hand. A key pulled out
/// mid-command is also caught by the core as a reader failure.
@MainActor
private final class ReaderWatch {
    private let changed: @MainActor (Bool) -> Void
    private var slotWatch: NSKeyValueObservation?
    private var slotStateWatch: NSKeyValueObservation?
    /// The card's last usable-or-not, so each change is told once.
    private var cardUsable: Bool?
    /// Counts the readers' changes, so a card watch from before one is
    /// not heard.
    private var generation = 0

    init(manager: TKSmartCardSlotManager, changed: @escaping @MainActor (Bool) -> Void) {
        self.changed = changed
        // Called on whatever thread the system changes the list on.
        slotWatch = manager.observe(\.slotNames, options: [.initial, .new]) { [weak self] manager, _ in
            let present = !manager.slotNames.isEmpty
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.readersChanged(present: present)
                }
            }
        }
    }

    private func readersChanged(present: Bool) {
        generation += 1
        slotStateWatch = nil
        cardUsable = nil
        if present {
            watchSlotState(generation: generation)
        }
        changed(present)
    }

    private func cardChanged(usable: Bool, generation: Int) {
        guard generation == self.generation, usable != cardUsable else { return }
        cardUsable = usable
        changed(usable)
    }

    private func watchSlotState(generation: Int) {
        guard let manager = TKSmartCardSlotManager.default, let name = manager.slotNames.first else { return }
        manager.getSlot(withName: name) { [weak self] slot in
            guard let slot else { return }
            let watch = slot.observe(\.state, options: [.initial, .new]) { [weak self] slot, _ in
                let usable = slot.state == .validCard
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.cardChanged(usable: usable, generation: generation)
                    }
                }
            }
            let handoff = Handoff(value: watch)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, generation == self.generation else { return }
                    self.slotStateWatch = handoff.value
                }
            }
        }
    }
}
