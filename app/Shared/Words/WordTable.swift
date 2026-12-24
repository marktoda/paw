import Foundation

/// The sentences that differ by where paw speaks. The app has room to say
/// what happened and why; AutoFill, a sheet over another app's form, says
/// what to do; setup has no store yet whose key could be named. A workflow
/// picks its table when it is made; every other sentence is the same in all.
struct WordTable: Sendable {
    /// The key plugged in is not the one expected.
    let differentKey: @Sendable (KeyMismatch) -> KeyErrorWords
    /// The key is in, but reading it failed.
    let keyUnreadable: @Sendable (Swift.Error) -> KeyErrorWords
    /// Face ID did not open `entry`, for a reason that is not a busy store
    /// (`FaceIdWords.notice`).
    let faceIdNotice: @Sendable (Swift.Error, _ entry: EntryRef) -> Notice

    static let app: WordTable = WordTable(
        differentKey: { mismatch in
            WordTable.namingBothKeys(
                mismatch, problem: "This isn't the key this store was set up with", expected: "The store's key")
        },
        keyUnreadable: { error in
            let why: String
            switch error as? KeyError {
            case .KeyRemoved?:
                why = "It stopped answering."
            case .Reader(let detail)?:
                why = "The key said: \(detail)."
            case let error?:
                why = KeyErrorWords(error, entry: "this password", table: .app).problem + "."
            case nil:
                if case .Failed(let message)? = error as? ConnectionError {
                    why = message
                } else {
                    why = describe(error)
                }
            }
            return KeyErrorWords(
                problem: KeyErrorWords.unreadable,
                nextStep: "\(why) Try again, or unplug the key and plug it back in.")
        },
        faceIdNotice: { error, entry in
            let paw = error as? PawError
            let nextStep = switch paw {
            case .FaceIdCancelled?, .FaceIdNotRecognised?: "Tap \(entry.name) to try again."
            case .FaceIdLockedOut?: FaceIdWords.lockedOutNextStep
            default: "Open \(entry.name) with your key."
            }
            let said = paw.flatMap(FaceIdWords.problem) ?? describe(error)
            return Notice(problem: said, nextStep: nextStep, keyEntry: entry)
        })

    /// `problem`, then both keys: the one in, and the one called `expected`.
    static func namingBothKeys(_ mismatch: KeyMismatch, problem: String, expected: String) -> KeyErrorWords {
        KeyErrorWords(
            problem: problem,
            nextStep: "This key: \(KeyErrorWords.spoken(mismatch.presented)). "
                + "\(expected): \(KeyErrorWords.spoken(mismatch.enrolled)). "
                + "Plug that one in and try again. No PIN try was used.")
    }

    static let autoFill = WordTable(
        differentKey: { _ in
            KeyErrorWords(problem: "This isn't your store's key", nextStep: "Plug in the key you set paw up with.")
        },
        keyUnreadable: { _ in
            KeyErrorWords(problem: KeyErrorWords.unreadable, nextStep: "Unplug it, plug it back in, then try again.")
        },
        faceIdNotice: { error, entry in
            let short: (problem: String, nextStep: String)? = switch error as? PawError {
            case .FaceIdLockedOut?: ("Face ID is locked", FaceIdWords.lockedOutNextStep)
            case .FaceIdChanged?: ("Face ID changed on this iPhone", "")
            case .FaceIdCancelled?, .FaceIdNotRecognised?, .FaceIdNotSetUp?: nil
            default: ("Face ID didn't open \(entry.name)", "")
            }
            guard let short else { return WordTable.app.faceIdNotice(error, entry) }
            return Notice(problem: short.problem, nextStep: short.nextStep, keyEntry: entry)
        })
}

/// AutoFill's own problems: a store it cannot read, an entry with nothing
/// of the kind asked for.
enum AutoFillWords {
    /// The request named no site paw could read.
    static let unknownSite = "paw can't tell which site this is."

    /// The store is there but could not be read, or the shared folder
    /// cannot be reached.
    static let storeUnreadable = (problem: "paw couldn't read your store", nextStep: "Open paw to fix it.")

    /// The entry has no password, or no one-time code.
    static func nothingToFill(_ entry: String, _ kind: AutoFillKind, fromList: Bool)
        -> (problem: String, nextStep: String) {
        ("\(entry) has no \(kind.missing)", fromList ? "Pick another entry." : "Add one in paw, then try again.")
    }
}
