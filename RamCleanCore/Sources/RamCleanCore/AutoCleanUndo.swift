import Foundation

/// Something moved to the Trash, and where it is in there, so it can be put back.
public struct TrashedItem: Codable, Equatable, Sendable {
    public var item: DiskItem
    public var inTrash: URL
    public init(item: DiskItem, inTrash: URL) { self.item = item; self.inTrash = inTrash }
}

/// An app an automatic clean quit.
public struct QuitApp: Codable, Equatable, Sendable {
    public var key: String
    public var name: String
    public var bytes: UInt64
    public init(key: String, name: String, bytes: UInt64) { self.key = key; self.name = name; self.bytes = bytes }
}

/// What the last automatic clean did (with any later cleans folded in until it's undone or
/// dismissed), so it can be undone from the Activity Log. Saved, so a RamClean restart keeps it.
public struct AutoCleanUndo: Codable, Equatable, Sendable {
    public var date: Date
    /// The notification's text, e.g. "Freed 2.9 GB of memory" / "Quit Xcode (idle, marked deadweight); …".
    public var title: String
    public var body: String
    public var trashed: [TrashedItem]
    /// The apps it quit; reopened on Undo.
    public var quit: [QuitApp]
    public var apps: [String] { quit.map(\.key) }

    /// After this long an Undo is dropped at launch: by then it would undo choices you've lived with.
    public static let keepFor: TimeInterval = 7 * 86_400

    public init(date: Date, title: String, body: String, trashed: [TrashedItem], quit: [QuitApp]) {
        self.date = date; self.title = title; self.body = body; self.trashed = trashed; self.quit = quit
    }

    /// The Undo to offer after a clean, and its notification's text; nil when it did nothing. App
    /// sweeps run every 15 minutes, so a clean joins one still waiting in the Activity Log rather
    /// than replacing it: an earlier clean's Undo isn't lost.
    public static func after(_ earlier: AutoCleanUndo?, quit: [QuitApp], trashed: [TrashedItem],
                             trigger: AutoCleanTrigger, madeRoomFor: String? = nil, at now: Date) -> (undo: AutoCleanUndo, notice: (title: String, body: String))? {
        func text(_ q: [QuitApp], _ t: [TrashedItem]) -> (title: String, body: String)? {
            AutoCleanSummary.text(quit: q.map { ($0.name, $0.bytes) }, trashed: t.map(\.item), trigger: trigger, madeRoomFor: madeRoomFor)
        }
        guard let notice = text(quit, trashed) else { return nil }
        let again = Set(quit.map(\.key))
        let allQuit = (earlier?.quit ?? []).filter { !again.contains($0.key) } + quit
        let allTrashed = (earlier?.trashed ?? []) + trashed
        let shown = text(allQuit, allTrashed) ?? notice
        return (AutoCleanUndo(date: now, title: shown.title, body: shown.body, trashed: allTrashed, quit: allQuit), notice)
    }

    /// What's left to undo once `items` have been put back another way; nil when nothing is.
    public func without(_ items: [TrashedItem]) -> AutoCleanUndo? {
        let back = Set(items.map(\.item.path))
        guard trashed.contains(where: { back.contains($0.item.path) }) else { return self }
        var left = self
        left.trashed.removeAll { back.contains($0.item.path) }
        return left.trashed.isEmpty && left.quit.isEmpty ? nil : left
    }

    /// Saves `undo`, or removes the file when there's nothing to undo.
    public static func save(_ undo: AutoCleanUndo?, to url: URL) {
        guard let undo else { try? FileManager.default.removeItem(at: url); return }
        if let data = try? HabitStore.encoder.encode(undo) { SafeFile.replace(url, with: data) }
    }

    /// The saved Undo, if it's recent and there's still something it can do: folders that have left
    /// the Trash since are dropped.
    public static func load(from url: URL, now: Date) -> AutoCleanUndo? {
        guard let data = try? Data(contentsOf: url), var undo = try? HabitStore.decoder.decode(AutoCleanUndo.self, from: data),
              now.timeIntervalSince(undo.date) < keepFor else { return nil }
        undo.trashed.removeAll { !FileManager.default.fileExists(atPath: $0.inTrash.path) }
        return undo.trashed.isEmpty && undo.quit.isEmpty ? nil : undo
    }
}
