import Foundation

// The choices `AppModel` makes around quitting, alerts and moving files, kept here without any
// AppKit so they can be tested.

/// Why quitting an app needs a confirmation, or nil when it can go quietly.
public enum QuitRisk {
    /// `protection`: why RamClean wouldn't have suggested it, for an app you chose yourself.
    public static func reason(unsaved: Bool, front: Bool, protection: ProtectionReason? = nil) -> String? {
        let parts = [reason(unsaved: unsaved, front: front), protection.flatMap(work)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// What quitting would cut short. Other protections are about habits, and you've decided.
    private static func work(_ p: ProtectionReason) -> String? {
        switch p {
        case .busy(let w): return "\(w.text): quitting would stop that."
        case .busyWork(let cpu): return "It's working (\(cpu)% CPU): quitting would stop that."
        case .hostsCommandLine(let names): return "It's running \(names.prefix(3).joined(separator: ", ")): quitting would stop that."
        default: return nil
        }
    }

    private static func reason(unsaved: Bool, front: Bool) -> String? {
        switch (unsaved, front) {
        case (true, true): return "It has unsaved changes, and you're using it right now."
        case (true, false): return "It has unsaved changes."
        case (false, true): return "You're using it right now."
        case (false, false): return nil
        }
    }
}

/// When to offer Force Quit for an app that was asked to quit: once it has stopped answering
/// for three seconds in a row, or at the deadline.
public struct ForceQuitWatch: Sendable {
    public let deadline: Date
    private var unresponsive = 0
    static let limit = 3

    public init(asked: Date, after seconds: Double) { deadline = asked.addingTimeInterval(seconds) }

    /// Feed in a look each second; true when it's time to offer.
    public mutating func offer(responding: Bool, now: Date) -> Bool {
        unresponsive = responding ? 0 : unresponsive + 1
        return unresponsive >= Self.limit || now >= deadline
    }
}

/// What to log and learn once it's known how a RamClean quit turned out.
public struct KillFollowUp: Equatable, Sendable {
    public enum Lesson: Equatable, Sendable {
        case none
        /// You wanted it: that answer becomes "keep".
        case keep
        /// It never quit: the "deadweight" answer recorded when you asked is taken back.
        case takeBack
    }
    public var kind: HabitEventKind
    public var detail: String
    public var lesson: Lesson

    /// `automatic`: quit by an automatic clean. Staying closed or refusing then teaches nothing,
    /// since the quit wasn't your answer, but reopening it still means "keep".
    public init(_ r: KillRecord, _ outcome: KillOutcome, automatic: Bool, now: Date) {
        let minutes = Int(now.timeIntervalSince(r.killedAt) / 60), window = Int(KillLabeler.regretWindow / 60)
        switch outcome {
        case .relaunched:
            kind = automatic ? .autoReopened : .regretRelaunch
            detail = "Reopened \(minutes) min after \(automatic ? "an automatic clean" : "RamClean") quit it"
            lesson = .keep
        case .stayedClosed:
            kind = .stayedClosed
            detail = automatic ? "Not reopened within \(window) min of an automatic clean quitting it"
                : "Not reopened within \(window) min of RamClean \(r.forced ? "force quitting" : "quitting") it"
            lesson = .none
        case .neverQuit:
            kind = .neverQuit
            detail = "Still open \(minutes) min after \(automatic ? "an automatic clean" : "RamClean") asked it to quit"
            lesson = automatic ? .none : .takeBack
        }
    }
}

/// Which scan a disk alert names things from.
public enum DiskAlertSource: Equatable, Sendable {
    /// The last scan is recent enough.
    case current
    /// Alert now from the last scan, minus anything since deleted, and refresh in the background.
    case savedThenRescan
    /// There's no scan yet: run one and alert when it's done.
    case waitForScan

    public static let freshFor: TimeInterval = 6 * 3600

    public static func choose(scannedAt: Date?, scanning: Bool, now: Date) -> DiskAlertSource {
        guard let scannedAt else { return .waitForScan }
        return !scanning && now.timeIntervalSince(scannedAt) < freshFor ? .current : .savedThenRescan
    }
}

/// The early "disk will be full in 2 days" warning: at most once a day, within three days.
public enum DiskForecastAlert {
    public static func isDue(enabled: Bool, fullInDays: Double?, lastSent: Date?, now: Date) -> Bool {
        guard enabled, let days = fullInDays, days <= 3 else { return false }
        return lastSent.map { now.timeIntervalSince($0) >= 86_400 } ?? true
    }
}

/// When to warn that disk space is going fast (`DiskHistory.fastLoss`).
public struct FastLossAlert: Equatable, Sendable {
    public static let repeatGap: TimeInterval = 6 * 3600
    /// Measuring what grew starts at about the same moment; the alert waits this long to name it.
    public static let nameWait: TimeInterval = 15 * 60
    /// And it has to still be going after this long: just after RamClean opens, free space reads low
    /// until macOS has worked out what it can clear.
    public static let confirmTime: TimeInterval = 2 * 60
    private var first: Date?

    public init() {}

    /// Call once per check. `measured`: folders have been measured since space began to go.
    public mutating func isDue(enabled: Bool, loss: DiskHistory.FastLoss?, measured: Bool, lastSent: Date?, now: Date) -> Bool {
        guard enabled, loss != nil else { first = nil; return false }
        if let lastSent, (0..<Self.repeatGap).contains(now.timeIntervalSince(lastSent)) { return false }
        let since = first ?? now
        first = since
        guard now.timeIntervalSince(since) >= (measured ? Self.confirmTime : Self.nameWait) else { return false }
        first = nil
        return true
    }
}

/// Moving a file off this Mac.
public enum MovePlan {
    /// Room to leave on the drive after the copy.
    static let spare: Int64 = 100 * 1_048_576

    public static func fits(size: Int64?, free: Int64?) -> Bool {
        guard let size, let free else { return true }
        return free >= size + spare
    }

    /// Where it goes in `folder`: its own name, or "name 2", "name 3"… when that's taken.
    public static func destination(for source: URL, in folder: URL, exists: (URL) -> Bool) -> URL {
        let base = source.deletingPathExtension().lastPathComponent, ext = source.pathExtension
        var dest = folder.appendingPathComponent(source.lastPathComponent)
        var n = 2
        while exists(dest) {
            dest = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return dest
    }
}
