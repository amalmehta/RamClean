import Foundation

/// Apps you're building rather than using: run from a build folder, or opened over and over in a day.
/// They open and close hundreds of times (one owner's: 911 in a day) and say nothing about what you
/// need open, so they're left out of the log and of what's learned without you tapping anything.
public enum TestBuild {
    private static let folders: Set<String> = [".build", "build", "deriveddata", "node_modules", "dist", "target", "out", "worktrees"]
    private static let temporary = ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"]
    /// Opened this many times in a day, it's being worked on, wherever it runs from.
    public static let launchesPerDay = 10

    /// True for an app at `path` that's build output. Installed apps never are.
    public static func isOne(path: String?) -> Bool {
        guard let path, path.hasPrefix("/"), !path.hasPrefix("/Applications/"), !path.hasPrefix("/System/") else { return false }
        if temporary.contains(where: path.hasPrefix) { return true }
        // Only what's above the app itself: "Target.app" is a name, not a build folder.
        return path.split(separator: "/").dropLast().contains { folders.contains($0.lowercased()) }
    }

    /// `rows` without the answers picked up from these on their own. Ones you tapped stay.
    static func clean(_ rows: [TrainingExample], launches: (_ key: String, _ on: Date) -> Int) -> [TrainingExample] {
        rows.filter { row in
            guard row.source == ManualQuit.source || row.source == ManualQuit.reopenedSource else { return true }
            return !isOne(path: row.features.bundleID) && launches(row.features.bundleID, row.date) < launchesPerDay
        }
    }
}

/// When menu bar and background apps last ran. They're never in front, so habits know nothing
/// about them, and without this they'd look like apps nobody opens.
public struct BackgroundAppLog: Codable, Equatable, Sendable {
    public private(set) var since: Date
    public private(set) var lastRun: [String: Date] = [:]

    public init(since: Date) { self.since = since }

    public init(contentsOf url: URL, now: Date) {
        self = (try? Data(contentsOf: url)).flatMap { try? HabitStore.decoder.decode(Self.self, from: $0) } ?? Self(since: now)
    }

    /// Notes what's running, once a day each. True when something changed.
    public mutating func note(_ bundleIDs: [String], at now: Date) -> Bool {
        var changed = false
        for id in bundleIDs where lastRun[id].map({ now.timeIntervalSince($0) >= 86_400 }) ?? true {
            lastRun[id] = now
            changed = true
        }
        return changed
    }

    public func save(to url: URL) {
        if let data = try? HabitStore.encoder.encode(self) { try? data.write(to: url, options: .atomic) }
    }
}

/// When an app was last opened by RamClean's own records, for the many macOS has no date for.
public struct AppRecord: Sendable {
    public var habits: [String: Date]
    public var watchingSince: Date
    public var background: BackgroundAppLog

    public init(habits: [String: Date], watchingSince: Date, background: BackgroundAppLog) {
        self.habits = habits; self.watchingSince = watchingSince; self.background = background
    }

    /// The last time it was open, and whether RamClean saw that. If not, it's how far back
    /// RamClean can vouch that it wasn't.
    public func lastOpened(_ bundleID: String, runsInBackground: Bool) -> (date: Date, seen: Bool) {
        if let d = [habits[bundleID], background.lastRun[bundleID]].compactMap({ $0 }).max() { return (d, true) }
        return (runsInBackground ? max(background.since, watchingSince) : watchingSince, false)
    }
}
