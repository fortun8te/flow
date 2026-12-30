import Foundation

struct WaitingDictations {
    struct Item: Equatable {
        let app: String
        var text: String
        var until: Date
    }

    static let patience: TimeInterval = 180
    private(set) var items: [Item] = []

    var isEmpty: Bool { items.isEmpty }

    /// This is what the clipboard holds, so a later short dictation never pushes out an earlier long one.
    var clipboardText: String { items.map(\.text).joined(separator: " ") }

    mutating func add(_ text: String, app: String, now: Date = Date()) {
        expire(now: now)
        let until = now.addingTimeInterval(Self.patience)
        if let index = items.firstIndex(where: { $0.app == app }) {
            items[index].text += " " + text
            items[index].until = until
        } else {
            items.append(Item(app: app, text: text, until: until))
        }
    }

    mutating func expire(now: Date = Date()) { items.removeAll { $0.until <= now } }

    func contains(app: String?) -> Bool { items.contains { $0.app == app } }

    /// Takes the words out, so they can only go in once.
    mutating func take(app: String) -> String? {
        guard let index = items.firstIndex(where: { $0.app == app }) else { return nil }
        return items.remove(at: index).text
    }

    mutating func removeAll() { items = [] }
}
