import Foundation

/// Noticing an app that has stopped responding (the spinning beachball), so you hear about it
/// when it happens rather than when you next need the app. RamClean only tells you and offers
/// Force Quit; it never force quits by itself, since that loses unsaved work.
public struct StuckWatch: Equatable, Sendable {
    /// An app must fail to answer at every check for this long before you're told.
    public static let stuckSeconds: TimeInterval = 180
    /// ...and you're told about the same app at most this often.
    public static let repeatGap: TimeInterval = 6 * 3600

    /// What one check found.
    public struct Change: Equatable, Sendable {
        /// Apps to tell you about now.
        public var stuck: [String] = []
        /// Apps you were told about that answer again (or quit): take the notice back.
        public var recovered: [String] = []
    }

    /// When each app was first seen not answering, in the current run of checks.
    public private(set) var since: [String: Date] = [:]
    /// When you were last told about each app.
    public private(set) var told: [String: Date] = [:]
    /// Apps with a notice out that hasn't been taken back.
    public private(set) var open: Set<String> = []

    public init() {}

    /// Call once per check. `unresponsive` are the running apps that didn't answer this time;
    /// `running` are all the apps that were asked. While the Mac is overloaded
    /// (`EaseLedger.backOffLoad` things wanting each core) every app answers late, so nothing is
    /// counted and the waits start over.
    public mutating func update(unresponsive: Set<String>, running: Set<String>, loadPerCore: Double = 0, now: Date) -> Change {
        var change = Change()
        let unresponsive = loadPerCore >= EaseLedger.backOffLoad ? [] : unresponsive.intersection(running)
        for key in Array(since.keys) where !unresponsive.contains(key) { since[key] = nil }
        for key in open.sorted() where !unresponsive.contains(key) {
            open.remove(key)
            change.recovered.append(key)
        }
        for key in unresponsive.sorted() {
            guard let first = since[key] else { since[key] = now; continue }
            guard now.timeIntervalSince(first) >= Self.stuckSeconds, !open.contains(key) else { continue }
            if let last = told[key], now.timeIntervalSince(last) < Self.repeatGap, now >= last { continue }
            told[key] = now
            open.insert(key)
            change.stuck.append(key)
        }
        told = told.filter { now.timeIntervalSince($0.value) < Self.repeatGap && $0.value <= now }
        return change
    }

    /// Forget an app (you force quit it, or turned the setting off).
    public mutating func remove(_ key: String) { since[key] = nil; open.remove(key) }

    public static func notice(_ name: String) -> (title: String, body: String) {
        ("\(name) has stopped responding",
         "It hasn't answered for \(Int(stuckSeconds / 60)) minutes. It may be busy with something long. Force quitting loses unsaved work.")
    }
}
