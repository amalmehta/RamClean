import Foundation

/// Whether far more wants the Mac's cores than it has, by the same lines easing uses, so the two
/// agree: overloaded at `EaseLedger.backOffLoad` things per core, over once it's under `resumeLoad`.
public struct OverloadWatch: Equatable, Sendable {
    public private(set) var isOverloaded = false

    public init() {}

    @discardableResult
    public mutating func update(loadPerCore: Double) -> Bool {
        isOverloaded = loadPerCore >= EaseLedger.backOffLoad || (isOverloaded && loadPerCore >= EaseLedger.resumeLoad)
        return isOverloaded
    }
}

/// Makes a long reading of the disk stand aside while the Mac is overloaded. Call `pace()` from any
/// of its threads between folders: it returns at once normally, and waits while there's an overload.
///
/// Why: measuring your folders took 679 s and 50 to 130% of a core while 400 to 900 things wanted
/// 16 cores (2027-01-01). Nobody waits for that reading, and it slowed the work people did wait for.
public final class OverloadPacer: @unchecked Sendable {
    /// The load is a one-minute average, so asking more often says nothing new.
    public static let every: TimeInterval = 5
    /// All waits together. Some Macs are overloaded all day, and what grew is worth knowing then too.
    public static let longestWait: TimeInterval = 3600
    /// The same for putting off the start.
    public static let longestDelay: TimeInterval = 3 * 3600

    private let lock = NSLock()
    private var watch = OverloadWatch()
    private var askedAt: TimeInterval?
    private var total: TimeInterval = 0
    private let load: () -> Double
    private let now: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void

    public init(load: @escaping () -> Double = { Ease.loadPerCore() ?? 0 },
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.load = load; self.now = now; self.sleep = sleep
    }

    /// Seconds spent waiting so far.
    public var waited: TimeInterval { lock.lock(); defer { lock.unlock() }; return total }

    public func pace() {
        // Waiting with the lock held makes the other threads wait as well, and counts it once.
        lock.lock(); defer { lock.unlock() }
        if let askedAt, now() - askedAt < Self.every { return }
        while total < Self.longestWait, watch.update(loadPerCore: load()) {
            sleep(Self.every)
            total += Self.every
        }
        askedAt = now()
    }
}

/// When to start measuring folders that are due.
public enum MeasureStart {
    /// Not during an overload, unless it has been put off for `OverloadPacer.longestDelay` already.
    public static func isAllowed(overloaded: Bool, dueSince: Date, now: Date) -> Bool {
        !overloaded || now.timeIntervalSince(dueSince) >= OverloadPacer.longestDelay
    }
}
