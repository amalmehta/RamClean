import Foundation

/// Keeps one check that never comes back from stopping every later one.
///
/// Only one check runs at a time, so a call that hangs inside one (a `sysctl` for the process
/// list did, for 15 and 34 minutes, 2026-12-31) used to end checking until RamClean was
/// restarted. A check that has run for `wait` seconds is given up on: the next one starts with
/// new readers on a new queue, and whatever the old one says later is thrown away.
///
/// Each check given up on leaves a thread behind, so the wait doubles every time (up to an hour)
/// and goes back to two minutes when a check finishes. Times are seconds the Mac has been awake
/// (`ProcessInfo.systemUptime`), so a check caught by sleep isn't counted as stuck.
public struct CheckGuard: Sendable {
    public static let firstWait: TimeInterval = 120
    public static let longestWait: TimeInterval = 3600

    public enum Start: Equatable, Sendable {
        /// Start a check, and hand this number back to `finish`.
        case go(Int)
        /// One is still running and may yet finish.
        case wait
        /// The running check is given up on: start another with new readers on a new queue.
        case replace(Int)
    }

    private var running: (id: Int, since: TimeInterval)?
    private var lastID = 0
    /// How long the running check is given before it's given up on.
    public private(set) var wait = CheckGuard.firstWait
    /// Checks given up on since the last one that finished.
    public private(set) var givenUp = 0

    public init() {}

    public mutating func start(uptime: TimeInterval) -> Start {
        if let running {
            // Uptime can't go back; if it seems to, measure from now.
            guard uptime >= running.since else { self.running?.since = uptime; return .wait }
            guard uptime - running.since >= wait else { return .wait }
            givenUp += 1
            wait = min(wait * 2, Self.longestWait)
        }
        let replacing = running != nil
        lastID += 1
        running = (lastID, uptime)
        return replacing ? .replace(lastID) : .go(lastID)
    }

    /// False for a check that was given up on: its result is old and must be dropped.
    public mutating func finish(_ id: Int) -> Bool {
        guard running?.id == id else { return false }
        running = nil
        wait = Self.firstWait
        givenUp = 0
        return true
    }
}
