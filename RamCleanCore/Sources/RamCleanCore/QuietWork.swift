import Foundation

/// What RamClean did today without asking: apps eased, idle apps quit by the automatic clean,
/// apps restarted while you were away, and folders it moved to the Trash. One plain line for
/// the menu bar panel, so silent work isn't invisible work.
public enum QuietWork {
    /// The detail every away-restart's log line starts with; manual restarts don't.
    public static let awayPrefix = "while you were away"

    /// Nil when nothing was done today. `events` is the recent log, in any order.
    public static func today(_ events: [HabitEvent], now: Date, calendar: Calendar = .current) -> String? {
        let day = events.filter { calendar.isDate($0.date, inSameDayAs: now) && $0.date <= now }
        let eased = names(day.filter { $0.kind == .eased })
        let quit = day.filter { $0.kind == .autoQuit }
        let restarted = names(day.filter { $0.kind == .restarted && ($0.detail ?? "").hasPrefix(awayPrefix) })
        let trashed = day.filter { $0.kind == .autoTrashed }
        var parts: [String] = []
        if !eased.isEmpty { parts.append("eased \(list(eased))") }
        if !quit.isEmpty {
            let freed = quit.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }
            parts.append("quit \(quit.count) idle app\(quit.count == 1 ? "" : "s")" + (freed > 0 ? " (\(WeeklySummary.bytes(freed)))" : ""))
        }
        if !restarted.isEmpty { parts.append("restarted \(list(restarted)) while you were away") }
        if !trashed.isEmpty {
            let freed = trashed.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }
            parts.append(freed > 0 ? "cleared \(WeeklySummary.bytes(freed)) of old build folders"
                                   : "cleared \(trashed.count) old build folder\(trashed.count == 1 ? "" : "s")")
        }
        guard !parts.isEmpty else { return nil }
        return "Today: " + parts.joined(separator: " · ")
    }

    /// Each app once, in the order first seen.
    static func names(_ events: [HabitEvent]) -> [String] {
        var seen = Set<String>()
        return events.sorted { $0.date < $1.date }.filter { seen.insert($0.key).inserted }.map(\.name)
    }

    /// "Chrome", "Chrome and Slack", "Chrome, Slack and 2 more".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more"
        }
    }
}
