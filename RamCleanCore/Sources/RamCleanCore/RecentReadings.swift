import Foundation

/// Memory and CPU over the last few minutes, for the small graphs behind the bars.
public struct RecentReadings: Sendable, Equatable {
    public struct Reading: Sendable, Equatable {
        public var at: Date
        public var memory: Double // 0…1
        public var cpu: Double // 0…1
    }
    /// A place on the graph: `x` runs from 0 (`span` ago) to 1 (the newest reading).
    public struct Point: Sendable, Equatable {
        public var x: Double
        public var y: Double
    }
    public static let span: TimeInterval = 180
    public private(set) var readings: [Reading] = []

    public init() {}

    public mutating func add(_ s: SystemSnapshot, at now: Date) {
        // The clock was set back: what's there no longer fits.
        if let last = readings.last, last.at > now { readings = [] }
        readings.append(Reading(at: now, memory: s.memoryUsedFraction, cpu: min(1, max(0, s.cpuPercent / 100))))
        readings.removeAll { now.timeIntervalSince($0.at) > Self.span }
    }

    public func points(_ value: KeyPath<Reading, Double>) -> [Point] {
        guard let end = readings.last?.at else { return [] }
        return readings.map { Point(x: 1 - end.timeIntervalSince($0.at) / Self.span, y: $0[keyPath: value]) }
    }
}
