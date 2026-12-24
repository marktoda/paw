import Foundation

/// An unsent change as the screens name it.
extension QueueItem {
    /// "Added github.com", "Renamed vpn to vpn-old".
    var title: String {
        let name = EntryRef(path: entry).name
        switch kind {
        case .added: return "Added \(name)"
        case .edited: return "Edited \(name)"
        case .deleted: return "Deleted \(name)"
        case .renamed:
            if let moved { return "Moved \(name) to \(moved.to)" }
            guard let previous else { return "Renamed \(name)" }
            return "Renamed \(EntryRef(path: previous).name) to \(name)"
        }
    }

    /// What discarding it does.
    var discardDetail: String {
        let name = EntryRef(path: entry).name
        switch kind {
        case .added: return "\(name) is removed from this \(Device.name)."
        case .edited: return "\(name) goes back to how it was."
        case .deleted: return "\(name) comes back."
        case .renamed:
            if let moved { return "\(name) moves back to \(moved.from)." }
            return "\(name) gets its old name back."
        }
    }

    /// The folders a rename moved the entry between; `nil` if it stayed.
    private var moved: (from: String, to: String)? {
        guard let previous else { return nil }
        let from = EntryRef(path: previous).folder
        let to = EntryRef(path: entry).folder
        let words = { (folder: String) in folder.isEmpty ? "the top" : folder }
        return from == to ? nil : (words(from), words(to))
    }
}

/// "14:02" today, "yesterday", "Mon" this week, else "3 Nov": when an
/// unsent change was saved.
func savedWhen(_ seconds: Int64, now: Date = Date()) -> String {
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    let day = pastDay(date, now: now)
    if !day.today, Calendar.current.isDateInYesterday(date) {
        return "yesterday"
    }
    return day.words
}
