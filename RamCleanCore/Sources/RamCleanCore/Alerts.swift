import Foundation

/// The three things RamClean watches with thresholds.
public enum Resource: String, Codable, CaseIterable, Sendable {
    case memory, cpu, disk

    public var title: String {
        switch self {
        case .memory: return "Memory"
        case .cpu: return "CPU"
        case .disk: return "Disk"
        }
    }
}

/// Decides when memory, CPU or disk has crossed its threshold and an alert is due.
///
/// - Memory alerts only when macOS says it's short, or it's nearly all used: a Mac that sits at
///   85–90% with no pressure is using its memory well (926 of one owner's 950 alerts, 2026-12-28).
/// - CPU must stay over its line for `cpuAlertMinutes` so a short spike doesn't fire.
/// - While a resource stays over, it alerts again at most every `alertRepeatMinutes`.
/// - Once it drops 3 points below the line it's "recovered", and the next crossing alerts right away.
/// - Snoozing silences one resource until the given time.
public struct ThresholdMonitor {
    public var prefs: Preferences
    private struct State { var overSince: Date?; var lastAlert: Date?; var snoozedUntil: Date? }
    private var states: [Resource: State] = [:]
    static let hysteresis = 3.0
    /// Memory this full alerts even with no pressure.
    public static let nearlyFull = 95.0

    public init(prefs: Preferences) { self.prefs = prefs }

    /// 0–100: how "full" the resource is.
    public static func level(_ r: Resource, _ s: SystemSnapshot) -> Double {
        switch r {
        case .memory: return s.pressure == .critical ? 100 : s.memoryUsedFraction * 100
        case .cpu: return s.cpuPercent
        case .disk: return (1 - s.diskFreeFraction) * 100
        }
    }

    public func threshold(_ r: Resource) -> Double {
        switch r {
        case .memory: return prefs.memoryAlertPercent
        case .cpu: return prefs.cpuAlertPercent
        case .disk: return prefs.diskAlertUsedPercent
        }
    }

    public func isOver(_ r: Resource, _ s: SystemSnapshot) -> Bool {
        let level = Self.level(r, s), line = threshold(r)
        guard r == .memory, s.pressure == .normal else { return level >= line }
        return level >= max(line, Self.nearlyFull)
    }

    public func isSnoozed(_ r: Resource, now: Date) -> Bool { states[r]?.snoozedUntil.map { now < $0 } ?? false }

    public mutating func snooze(_ r: Resource, until date: Date) {
        states[r, default: State()].snoozedUntil = date
    }

    /// Feed every sample in; returns the resources whose alert is due now.
    public mutating func update(_ s: SystemSnapshot, now: Date) -> [Resource] {
        guard prefs.alertsEnabled else { return [] }
        var due: [Resource] = []
        for r in Resource.allCases {
            var st = states[r] ?? State()
            let level = Self.level(r, s), line = threshold(r)
            if isOver(r, s) {
                st.overSince = st.overSince ?? now
            } else {
                st.overSince = nil
                if level < line - Self.hysteresis { st.lastAlert = nil } // recovered: re-arm
            }
            if let since = st.overSince {
                let sustained = now.timeIntervalSince(since) >= (r == .cpu ? prefs.cpuAlertMinutes * 60 : 0)
                let repeatOK = st.lastAlert.map { now.timeIntervalSince($0) >= prefs.alertRepeatMinutes * 60 } ?? true
                let awake = st.snoozedUntil.map { now >= $0 } ?? true
                if sustained && repeatOK && awake {
                    st.lastAlert = now
                    due.append(r)
                }
            }
            states[r] = st
        }
        return due
    }
}

/// Decides when "too many builds at once" is due from the number of builds alone.
///
/// The CPU line can't be relied on for this: with builds fighting over the cores, CPU hovers
/// around the line and keeps restarting its two-minute count (18 minutes at a 97% line with no
/// alert, 2026-12-31). So the count is watched by itself:
/// - more builds than the limit for `wait` in a row, so a build that starts and ends doesn't fire;
/// - while it stays over, again at most every `alertRepeatMinutes`;
/// - after dropping back to the limit the next crossing alerts, but never within `minimumGap`
///   of the last one, so builds finishing and starting around the limit don't nag.
public struct BuildCountMonitor {
    public var prefs: Preferences
    public static let wait: TimeInterval = 60
    public static let minimumGap: TimeInterval = 600
    private var overSince: Date?
    private var lastAlert: Date?
    private var recovered = true
    private var snoozedUntil: Date?

    public init(prefs: Preferences) { self.prefs = prefs }

    public mutating func snooze(until date: Date) { snoozedUntil = date }

    /// The alert just went out another way (the CPU line was crossed): don't send it twice.
    public mutating func noteAlert(now: Date) { lastAlert = now; recovered = false }

    /// Whether an alert now would come too soon after the last one.
    public func tooSoon(now: Date) -> Bool {
        guard let last = lastAlert else { return false }
        let gap = recovered ? Self.minimumGap : max(Self.minimumGap, prefs.alertRepeatMinutes * 60)
        return now.timeIntervalSince(last) < gap
    }

    /// Feed every check in; true when the alert is due now.
    public mutating func update(builds count: Int, now: Date) -> Bool {
        guard prefs.alertsEnabled, count > max(1, Int(prefs.maxBuildsAtOnce)) else {
            overSince = nil
            recovered = true
            return false
        }
        let since = overSince ?? now
        overSince = since
        guard now.timeIntervalSince(since) >= Self.wait, !tooSoon(now: now),
              snoozedUntil.map({ now >= $0 }) ?? true else { return false }
        noteAlert(now: now)
        return true
    }
}

/// The one-tap fix offered as a notification button.
public struct AlertAction: Equatable, Sendable {
    public enum Kind: String, Sendable { case quit, trash, restart, pauseBuilds }
    public var kind: Kind
    /// App key for `.quit` and `.restart`, file path for `.trash`, empty for `.pauseBuilds`
    /// (which builds are extra is worked out afresh when the button is pressed).
    public var target: String
    public var label: String
}

/// What an alert notification says.
public struct AlertContent: Equatable, Sendable {
    public var resource: Resource
    public var title: String
    public var body: String
    public var action: AlertAction?
}

/// Turns a crossed threshold into a notification with concrete recommendations.
public enum AlertRecommender {
    static func pct(_ x: Double) -> String { "\(Int(x.rounded()))%" }

    /// Apps worth quitting: not protected, deadweight first, then the biggest.
    static func quittable(_ list: [Assessment], by key: (Assessment) -> Double, minimum: Double) -> [Assessment] {
        list.filter { a in
            guard a.group.kind == .app, key(a) >= minimum else { return false }
            if case .protected = a.verdict { return false }
            return true
        }
        .sorted { (a, b) in
            if a.isSuggestable != b.isSuggestable { return a.isSuggestable }
            return key(a) > key(b)
        }
    }

    /// "idle 3 h" style hint for an app, skipping the protection reason.
    static func why(_ a: Assessment) -> String {
        a.reasons.first { !$0.contains("%") }?.lowercased() ?? ""
    }

    /// `grown` names apps whose memory has swelled since they started; restarting the biggest
    /// is offered when nothing idle is worth quitting.
    public static func memory(_ s: SystemSnapshot, _ list: [Assessment], grown: [String: MemoryGrowth.Growth] = [:]) -> AlertContent {
        let title = "Memory is \(pct(s.memoryUsedFraction * 100)) full"
        var body = "\(HumanFormat.bytes(s.usedMemory)) of \(HumanFormat.bytes(s.totalMemory)) used"
        if s.pressure != .normal { body += ", pressure \(s.pressure.label.lowercased())" }
        body += ". "
        let picks = Array(quittable(list, by: { $0.group.memoryMB }, minimum: 100).prefix(2))
        if picks.isEmpty {
            if let (a, g) = list.compactMap({ a in grown[a.group.habitKey].map { (a, $0) } }).max(by: { $0.1.freed < $1.1.freed }) {
                body += "Nothing idle is worth quitting, but \(a.group.name) has grown from \(HumanFormat.bytes(g.from)) to \(HumanFormat.bytes(g.to)) since it started. Restarting it would free about \(HumanFormat.bytes(g.freed))."
                return AlertContent(resource: .memory, title: title, body: body,
                                    action: AlertAction(kind: .restart, target: a.group.habitKey, label: "Restart \(a.group.name)"))
            }
            if let big = list.filter({ $0.group.kind == .app }).max(by: { $0.group.memoryBytes < $1.group.memoryBytes }) {
                body += "Nothing idle is worth quitting; the biggest is \(big.group.name) (\(HumanFormat.bytes(big.group.memoryBytes)), \(why(big)))."
            }
            return AlertContent(resource: .memory, title: title, body: body, action: nil)
        }
        let freed = picks.reduce(UInt64(0)) { $0 + $1.group.memoryBytes }
        body += "Quit " + picks.map { "\($0.group.name) (\(HumanFormat.bytes($0.group.memoryBytes)), \(why($0)))" }.joined(separator: " and ")
        body += " to free about \(HumanFormat.bytes(freed))."
        let top = picks[0]
        return AlertContent(resource: .memory, title: title, body: body,
                            action: AlertAction(kind: .quit, target: top.group.habitKey, label: "Quit \(top.group.name)"))
    }

    /// The CPU alert when the cause is more builds running together than `limit`. Quitting an idle
    /// app wouldn't help then, so it names the projects that are building instead, and its one-tap
    /// fix pauses the newest builds over the limit. Nil at or under the limit: the ordinary CPU
    /// alert applies.
    public static func tooManyBuilds(_ s: SystemSnapshot, _ builds: [BuildJob], limit: Int) -> AlertContent? {
        let limit = max(1, limit), extra = builds.count - limit
        guard extra > 0 else { return nil }
        let body = "\(builds.count) builds are running together (\(BuildLoad.summary(builds))) and CPU is at \(pct(s.cpuPercent)). "
            + "They share the same cores, so each one slows the others. "
            + "Pause the newest \(extra == 1 ? "one" : "\(extra)") and RamClean starts \(extra == 1 ? "it" : "them") again, one at a time, as the others finish."
        return AlertContent(resource: .cpu, title: "Too many builds at once", body: body,
                            action: AlertAction(kind: .pauseBuilds, target: "", label: BuildPause.buttonLabel(extra)))
    }

    /// `builds` are the builds working now; over `buildLimit` of them, that's what the alert says.
    public static func cpu(_ s: SystemSnapshot, _ list: [Assessment], builds: [BuildJob], buildLimit: Int,
                           eased: Set<String> = []) -> AlertContent {
        tooManyBuilds(s, builds, limit: buildLimit) ?? cpu(s, list, eased: eased)
    }

    /// `eased` are the apps already slowed (see `Ease`): they're behind everything else, so
    /// quitting one wouldn't cool things down and it isn't offered.
    public static func cpu(_ s: SystemSnapshot, _ list: [Assessment], eased: Set<String> = []) -> AlertContent {
        let title = "CPU is at \(pct(s.cpuPercent))"
        let picks = Array(quittable(list.filter { !eased.contains($0.group.habitKey) }, by: { $0.cpuAverage }, minimum: 10).prefix(2))
        if picks.isEmpty {
            var body = "Nothing idle is using much CPU."
            if let busy = list.max(by: { $0.cpuAverage < $1.cpuAverage }), busy.cpuAverage >= 5 {
                var reason = ""
                if case .protected(let r) = busy.verdict { reason = ", \(r.text.lowercased())" }
                else if eased.contains(busy.group.habitKey) { reason = ", already eased" }
                body = "Busiest: \(busy.group.name) (\(pct(busy.cpuAverage)) CPU\(reason)). Nothing idle is worth quitting."
            }
            return AlertContent(resource: .cpu, title: title, body: body, action: nil)
        }
        let body = "Quit " + picks.map { "\($0.group.name) (\(pct($0.cpuAverage)) CPU, \(why($0)))" }.joined(separator: " or ") + " to cool things down."
        let top = picks[0]
        return AlertContent(resource: .cpu, title: title, body: body,
                            action: AlertAction(kind: .quit, target: top.group.habitKey, label: "Quit \(top.group.name)"))
    }

    /// The early warning: the disk isn't over its line yet, but will be in `days` at this rate.
    public static func diskForecast(_ s: SystemSnapshot, _ report: DiskReport?, growth: DiskGrowth? = nil, days: Double, lossPerDay: Double) -> AlertContent {
        var content = disk(s, report, growth: growth)
        let when = days < 1.5 ? "about a day" : "about \(Int(days.rounded())) days"
        content.title = "Disk will be full in \(when)"
        content.body = "Free space is shrinking by \(HumanFormat.bytes(UInt64(lossPerDay))) a day. " + content.body
        return content
    }

    /// Free space dropping within hours, whatever the alert line says.
    public static func diskFastLoss(_ s: SystemSnapshot, _ report: DiskReport?, growth: DiskGrowth? = nil,
                                    loss: DiskHistory.FastLoss, now: Date) -> AlertContent {
        var content = disk(s, report, growth: growth)
        let hours = Int((now.timeIntervalSince(loss.since) / 3600).rounded())
        content.title = "Disk space is going fast"
        content.body = "\(HumanFormat.bytes(UInt64(loss.lost))) went in the last \(hours <= 1 ? "hour" : "\(hours) hours"). " + content.body
        return content
    }

    public static func disk(_ s: SystemSnapshot, _ report: DiskReport?, growth: DiskGrowth? = nil) -> AlertContent {
        let title = "Disk is \(pct((1 - s.diskFreeFraction) * 100)) full"
        var body = "Only \(HumanFormat.bytes(UInt64(max(0, s.diskFree)))) free. "
        // The cause first: what to clear is often somewhere else entirely.
        if let grown = growth?.items.prefix(2), !grown.isEmpty {
            body += "Grew most lately: " + grown.map { "\($0.name) (+\(HumanFormat.bytes(UInt64($0.bytes))))" }.joined(separator: ", ") + ". "
        }
        guard let report else {
            return AlertContent(resource: .disk, title: title, body: body + "Open RamClean to see what to clear.", action: nil)
        }
        func size(_ i: DiskItem) -> String { HumanFormat.bytes(UInt64(max(0, i.bytes ?? 0))) }
        // Rebuildable things first: caches, and build files in projects you've stopped working on.
        let rebuildable = (report.items(.cache) + report.items(.buildArtifact)).filter(\.canTrash)
            .sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        let clear = rebuildable.prefix(2)
        let apps = report.items(.unusedApp).prefix(2)
        let moves = (report.items(.largeFile) + report.items(.oldDownload)).filter(\.suggestMove)
            .sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }.prefix(2)
        var parts: [String] = []
        if !clear.isEmpty {
            parts.append("Clear " + clear.map { "\($0.name) (\(size($0)))" }.joined(separator: ", ") + ", which rebuild on their own")
        }
        if !apps.isEmpty {
            parts.append("uninstall " + apps.map { "\($0.name) (\(size($0)), unused for months)" }.joined(separator: ", "))
        }
        if !moves.isEmpty {
            parts.append("move " + moves.map { "\($0.name) (\(size($0)))" }.joined(separator: ", ") + " to an external drive")
        }
        if let trash = report.items(.trash).first, let b = trash.bytes, b > 0 {
            parts.append("empty the Trash (\(HumanFormat.bytes(UInt64(b))))")
        }
        body += parts.isEmpty ? "No big caches or old files found; see RamClean for large files." : parts.joined(separator: "; ") + "."
        let action = clear.first.map { AlertAction(kind: .trash, target: $0.path, label: "Trash \($0.name)") }
        return AlertContent(resource: .disk, title: title, body: body, action: action)
    }
}
