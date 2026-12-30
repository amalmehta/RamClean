import Foundation

/// Clears out answers learned before `ManualQuit.restartGrace` existed, when quitting and
/// reopening an app within 30 minutes always became a "keep", restarts included.
public enum RestartCleanup {
    /// `rows` without the "regret" answers that were only restarts. The ones where RamClean had
    /// quit the app stay as they are. The rest came from quitting it yourself: gone if the app was
    /// back within the grace period, otherwise kept once per app per day under their own source.
    public static func clean(_ rows: [TrainingExample], events: [HabitEvent], calendar: Calendar = .current) -> [TrainingExample] {
        var regrets: [String: [Date]] = [:], launches: [String: [Date]] = [:]
        for e in events {
            if e.kind == .regretRelaunch { regrets[e.key, default: []].append(e.date) }
            if e.kind == .launched { launches[e.key, default: []].append(e.date) }
        }
        // Dates are saved to the second, so allow for one being rounded down.
        func happened(_ dates: [Date]?, after date: Date, within seconds: TimeInterval) -> Bool {
            dates?.contains { (-1...seconds).contains($0.timeIntervalSince(date)) } ?? false
        }
        var seen = Set<String>()
        return rows.compactMap { row in
            guard row.source == "regret" else { return row }
            let key = row.features.bundleID
            if happened(regrets[key], after: row.date, within: KillLabeler.regretWindow + 60) { return row }
            if happened(launches[key], after: row.date, within: ManualQuit.restartGrace) { return nil }
            guard seen.insert("\(calendar.startOfDay(for: row.date).timeIntervalSince1970) \(key)").inserted else { return nil }
            var kept = row
            kept.source = ManualQuit.reopenedSource
            return kept
        }
    }
}
