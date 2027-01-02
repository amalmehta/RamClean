import Foundation

/// How often RamClean checks, and how much slack it gives macOS to line the wake-up up with
/// others. A timer that fires on the dot wakes the CPU on its own; with tolerance, macOS moves
/// it a little so several wake-ups share one, and the CPU stays idle longer in between (Apple's
/// energy guide recommends at least 10% of the interval).
public struct CheckSchedule: Equatable, Sendable {
    public var interval: TimeInterval
    public var tolerance: TimeInterval

    /// Every 60 s at most while you're away (screen locked, display asleep, or another user
    /// switched in) or in Low Power Mode: nobody reads a notification then.
    public static let relaxedInterval: TimeInterval = 60

    /// While memory is fine and nothing of RamClean's is on screen.
    public static let calmInterval: TimeInterval = 30

    /// While the Mac is overloaded: each check then takes time from whatever you're waiting for,
    /// and everything it looks at is measured over minutes anyway.
    public static let overloadedInterval: TimeInterval = 30

    /// Nothing is near a line RamClean would act on. macOS signals memory pressure by itself,
    /// which brings the next check forward, so checking less often then misses nothing.
    public static func isCalm(_ s: SystemSnapshot, prefs: Preferences) -> Bool {
        s.pressure == .normal
            && s.memoryUsedFraction * 100 < min(prefs.memoryTriggerPercent, prefs.memoryAlertPercent) - 5
            && s.cpuPercent < min(70, prefs.cpuAlertPercent - 10)
    }

    public init(every setting: TimeInterval, lowPower: Bool, away: Bool, calm: Bool = false, overloaded: Bool = false) {
        var interval = max(5, setting)
        if calm { interval = max(Self.calmInterval, interval) }
        if overloaded { interval = max(Self.overloadedInterval, interval) }
        if lowPower || away { interval = max(Self.relaxedInterval, interval) }
        self.interval = interval
        self.tolerance = interval * 0.1
    }
}

/// When RamClean hands its free memory back on its own, besides after disk scans and when macOS
/// signals memory pressure. malloc keeps freed pages for reuse; over a week of checks that left
/// RamClean at 133 MB with 51 MB actually in use (2026-12-14). At once an hour it still went from
/// 43 to 49 MB within 12 minutes, all of it freed memory (2026-12-28). Each one takes 2 to 10 ms.
public struct ReliefSchedule: Sendable {
    /// Drawing a window needs memory for a moment that's free again once it's gone.
    public static let afterWindow: TimeInterval = 30
    /// Windows can come and go often; this is as often as it's worth doing.
    public static let closest: TimeInterval = 5 * 60

    public var interval: TimeInterval
    private var last: Date
    private var next: Date

    public init(start: Date, interval: TimeInterval = 10 * 60) {
        self.interval = interval
        last = start
        next = start + interval
    }

    /// The last window went off screen: be due soon instead of up to 10 minutes from now.
    public mutating func windowClosed(now: Date) {
        next = min(next, max(now + Self.afterWindow, last + Self.closest))
    }

    /// True once it's time for the next relief (or after a clock jump back), and starts the next wait.
    public mutating func due(now: Date) -> Bool {
        guard now >= next || now < last else { return false }
        last = now
        next = now + interval
        return true
    }
}

/// When to retrain after a new answer. One answer among hundreds hardly moves the model, and each
/// training re-reads them all, so with plenty of answers they wait and train together.
public enum TrainingSchedule {
    /// Lets an app that's busy quitting finish first.
    public static let shortest: TimeInterval = 15
    public static let spacing: TimeInterval = 15 * 60
    /// With fewer answers than this, each one still counts for a lot.
    public static let plenty = 100

    public static func delay(answers: Int, lastTrained: Date?, now: Date) -> TimeInterval {
        guard answers >= plenty, let lastTrained else { return shortest }
        let since = now.timeIntervalSince(lastTrained)
        guard since >= 0 else { return shortest } // the clock went back
        return max(shortest, spacing - since)
    }
}
