import Foundation

/// Restarting apps whose memory has swollen, while nobody is at the Mac: you come back to the
/// same app, lighter, instead of being asked about it. Off until turned on, and only when the
/// restart costs nothing: macOS is set to reopen an app's windows, RamClean can see there are
/// no unsaved changes, and the app is one you keep but aren't in the middle of using.
public struct AwayRestartPolicy {
    public var prefs: Preferences

    /// Away (screen locked, display asleep, another user switched in) at least this long first.
    public static let awayMinutes = 10.0
    /// The same app at most this often, however fast it swells again.
    public static let perAppGap: TimeInterval = 86_400
    /// An app that hasn't exited this long after being asked is showing a prompt or stuck: it's
    /// left as it is, and not reopened when it's quit later.
    public static let exitWait: TimeInterval = 60

    public init(prefs: Preferences) { self.prefs = prefs }

    /// Apps to restart now, biggest growth first. `grown` is `MemoryGrowth`'s list (at least 1 GB
    /// and twice the app's low point). `keepsWindows` is macOS's "Close windows when quitting an
    /// application" turned off; `canSeeUnsaved` is Accessibility access. Only apps with a keep
    /// verdict: protected ones are off-limits (in front, used in the last 20 minutes, busy,
    /// terminal work, always keep), and deadweight ones are for quitting, not restarting.
    public func apps(_ assessments: [Assessment], grown: [String: MemoryGrowth.Growth], awayFor: TimeInterval?,
                     keepsWindows: Bool, canSeeUnsaved: Bool, last: [String: Date], now: Date) -> [Assessment] {
        guard prefs.restartSwollenWhileAway, keepsWindows, canSeeUnsaved,
              let away = awayFor, away >= Self.awayMinutes * 60 else { return [] }
        return assessments.filter { a in
            let key = a.group.habitKey
            guard a.group.kind == .app, a.verdict == .keep, (grown[key]?.freed ?? 0) > 0 else { return false }
            if let before = last[key], now.timeIntervalSince(before) < Self.perAppGap { return false }
            return true
        }
        .sorted { (grown[$0.group.habitKey]?.freed ?? 0) > (grown[$1.group.habitKey]?.freed ?? 0) }
    }

    /// The one notification when you're back; nil when nothing was restarted.
    public static func notice(_ done: [(name: String, freed: UInt64)]) -> (title: String, body: String)? {
        guard !done.isEmpty else { return nil }
        let freed = done.reduce(UInt64(0)) { $0 + $1.freed }
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: freed), countStyle: .memory)
        let they = done.count == 1 ? "it" : "they"
        return ("Restarted \(AutoCleanSummary.list(done.map(\.name))) while you were away",
                "Freed about \(size) \(they) had built up. No unsaved changes, and macOS reopened \(done.count == 1 ? "its" : "their") windows.")
    }
}
