import Foundation

public enum Verdict: Equatable, Sendable {
    case protected(ProtectionReason)
    case deadweight
    case keep
}

/// RamClean's opinion of one app right now.
public struct Assessment: Identifiable, Equatable, Sendable {
    public var group: AppGroup
    public var features: FeatureVector
    public var score: Double
    public var usedModel: Bool
    public var verdict: Verdict
    public var cpuAverage: Double
    /// False while the app is too newly opened for its average to mean anything (`CPUHistory.unsettled`).
    public var cpuSettled: Bool = true
    /// False when the app hasn't been in front since RamClean started watching.
    public var everActive: Bool = true
    /// Days in the last 7 you had it in front for at least a minute.
    public var daysUsed7d: Int = 0
    /// Your recent answers about it, oldest first.
    public var recentAnswers: [HabitAnswer] = []
    public var id: String { group.id }

    public var isSuggestable: Bool { verdict == .deadweight }
}

/// Turns grouped processes + habits + protections + the model into verdicts.
public struct Assessor {
    public var prefs: Preferences
    public var frontmostKey: String?
    public var selfBundleID: String?
    public var audioPIDs: Set<Int32>
    /// Busy apps by group id, from `ActiveWork` on the sampling queue.
    public var activeWork: [String: ActiveWorkReason]
    public var cpuAverages: [String: Double]
    /// Groups whose average doesn't count against them yet.
    public var unsettled: Set<String>
    public var now: Date

    public init(prefs: Preferences, frontmostKey: String?, selfBundleID: String?, audioPIDs: Set<Int32>,
                activeWork: [String: ActiveWorkReason] = [:], cpuAverages: [String: Double],
                unsettled: Set<String> = [], now: Date) {
        self.prefs = prefs; self.frontmostKey = frontmostKey; self.selfBundleID = selfBundleID
        self.audioPIDs = audioPIDs; self.activeWork = activeWork; self.cpuAverages = cpuAverages; self.unsettled = unsettled; self.now = now
    }

    public func assess(_ groups: [AppGroup], stats: (String) -> HabitStats,
                       score: (FeatureVector) -> (value: Double, usedModel: Bool)) -> [Assessment] {
        let calendar = Calendar.current
        let hour = Double(calendar.component(.hour, from: now)), weekend = calendar.isDateInWeekend(now)
        return groups.map { g in
            let s = stats(g.habitKey)
            let cpu = cpuAverages[g.id] ?? (g.cpuPercent + g.hostedCPUPercent)
            let work = activeWork[g.id]
            let playing = work == .playingAudio || g.pids.contains(where: audioPIDs.contains)
            let f = FeatureVector.make(group: g, stats: s, cpuAverage: cpu, playingAudio: playing,
                                       hourOfDay: hour, isWeekend: weekend)
            let ctx = ProtectionContext(prefs: prefs, frontmostKey: frontmostKey, selfBundleID: selfBundleID,
                                        activeWork: work, cpuAverage: cpu, minutesSinceActive: s.minutesSinceActive,
                                        everActive: s.everActive)
            let reason = ProtectionRules.reason(for: g, ctx)
            // Only apps that could be suggested need the model: a prediction for each of the
            // hundreds of background processes was most of the time spent on every check.
            let (value, usedModel) = reason == nil ? score(f) : (HeuristicScorer.score(f), false)
            let verdict: Verdict = reason.map { .protected($0) } ?? (value >= prefs.deadweightThreshold ? .deadweight : .keep)
            return Assessment(group: g, features: f, score: value, usedModel: usedModel, verdict: verdict, cpuAverage: cpu,
                              cpuSettled: !unsettled.contains(g.id),
                              everActive: s.everActive, daysUsed7d: s.daysUsed7d, recentAnswers: s.recentAnswers)
        }
    }
}

/// Suggestions about one app since you last answered one, for backing off.
public struct SuggestionHistory: Equatable, Sendable {
    public var last: Date
    public var ignored: Int
    public init(last: Date, ignored: Int) { self.last = last; self.ignored = ignored }
}

/// Decides whether to send a notification now, and about which app.
public struct SuggestionPolicy {
    public var prefs: Preferences

    public init(prefs: Preferences) { self.prefs = prefs }

    public func memoryIsTight(_ s: SystemSnapshot) -> Bool {
        s.pressure != .normal || s.memoryUsedFraction * 100 >= prefs.memoryTriggerPercent
    }

    /// However often you ignore an app's suggestions, it's asked about again after this long.
    public static let longestCooldown: TimeInterval = 7 * 86_400
    /// And suggestions as a whole never get further apart than this.
    public static let longestGap: TimeInterval = 4 * 3600

    /// How long to leave an app alone after suggesting it: `cooldownHours`, doubled for each
    /// further suggestion in a row you didn't answer.
    public func cooldown(ignored: Int) -> TimeInterval {
        let base = prefs.cooldownHours * 3600
        return max(base, min(Self.longestCooldown, base * pow(2, Double(min(max(0, ignored - 1), 20)))))
    }

    /// The least time between any two suggestions: doubled for every three in a row you didn't
    /// answer, except while macOS says memory is short.
    public func gap(ignoredInARow: Int, pressure: MemoryPressure) -> TimeInterval {
        let base = prefs.minMinutesBetweenNotifications * 60
        guard pressure == .normal else { return base }
        return max(base, min(Self.longestGap, base * pow(2, Double(min(ignoredInARow / 3, 20)))))
    }

    /// Suggestions at the end of the log that no answer of yours followed.
    public static func ignoredInARow(_ events: [HabitEvent]) -> Int {
        var n = 0
        for e in events.reversed() {
            switch e.kind {
            case .suggested: n += 1
            case .kept, .alwaysKept, .quitBySuggestion: return n
            default: continue
            }
        }
        return n
    }

    /// True when the automatic clean will quit this app by itself once it has been idle long
    /// enough: it's on, and the app is a Dock app big enough for the sweep (a deadweight verdict
    /// is assumed). Asking "Quit?" about it first only interrupts, so it isn't asked about unless
    /// macOS says memory is short right now, when a sooner answer is worth it. It still shows,
    /// with its Quit button, in the menu bar panel and the window.
    public func leftToAutoClean(_ a: Assessment, system: SystemSnapshot) -> Bool {
        prefs.autoCleanEnabled && system.pressure == .normal
            && a.group.kind == .app && a.group.memoryMB >= prefs.minAppMemoryMB
    }

    public func pick(from assessments: [Assessment], system: SystemSnapshot, lastNotified: [String: Date],
                     lastAnyNotification: Date?, history: (String) -> SuggestionHistory? = { _ in nil },
                     ignoredInARow: Int = 0, eased: Set<String> = [], now: Date) -> Assessment? {
        guard prefs.notificationsEnabled else { return nil }
        if let last = lastAnyNotification,
           now.timeIntervalSince(last) < gap(ignoredInARow: ignoredInARow, pressure: system.pressure) { return nil }
        let tight = memoryIsTight(system)
        let candidates = assessments.filter { a in
            guard a.isSuggestable, !leftToAutoClean(a, system: system) else { return false }
            if let last = lastNotified[a.group.habitKey], now.timeIntervalSince(last) < prefs.cooldownHours * 3600 { return false }
            if let h = history(a.group.habitKey), now.timeIntervalSince(h.last) < cooldown(ignored: h.ignored) { return false }
            let bigEnough = tight && a.group.memoryMB >= prefs.minAppMemoryMB
            // An eased app's CPU is already out of your way, so it's no reason to ask.
            let cpuHog = a.cpuSettled && a.cpuAverage >= prefs.cpuHogPercent && !eased.contains(a.group.habitKey)
            return bigEnough || cpuHog
        }
        return candidates.max { $0.group.memoryMB * $0.score < $1.group.memoryMB * $1.score }
    }
}

/// Rolling CPU averages per group, so a single spike doesn't count as "busy".
public struct CPUHistory {
    private struct Readings {
        var pid: Int32?
        var list: [(at: Date, cpu: Double)] = []
    }
    private var samples: [String: Readings] = [:]
    public var window: Int
    /// Readings older than this don't count, so the average covers the same three minutes when
    /// checks are further apart.
    public static let maxAge: TimeInterval = 180
    /// An app's average says little until its readings span this long: opening takes a burst of CPU,
    /// and one reading of that used to be its whole average (Google Chrome, just opened and holding
    /// 2.1 MB, was suggested for quitting as a CPU hog, 2027-01-01).
    public static let settleTime: TimeInterval = 90
    public static let settleReadings = 3
    /// Dock apps opened too recently for their average to count against them, as of the last check.
    public private(set) var unsettled: Set<String> = []

    public init(window: Int = 12) { self.window = window }

    public mutating func record(_ groups: [AppGroup], now: Date = Date()) -> [String: Double] {
        // Each group's readings are moved to the new table and changed in place there. Changing a
        // copy while the old table still held it copied every array on every check.
        var next: [String: Readings] = [:], averages: [String: Double] = [:]
        next.reserveCapacity(groups.count); averages.reserveCapacity(groups.count)
        unsettled = []
        for g in groups {
            var s = samples.removeValue(forKey: g.id) ?? next.removeValue(forKey: g.id) ?? Readings(pid: g.mainPID)
            // Reopened since: what it used before says nothing about it now.
            if s.pid != g.mainPID { s = Readings(pid: g.mainPID) }
            s.list.removeAll { now.timeIntervalSince($0.at) > Self.maxAge }
            s.list.append((now, g.cpuPercent + g.hostedCPUPercent))
            if s.list.count > window { s.list.removeFirst(s.list.count - window) }
            averages[g.id] = s.list.reduce(0) { $0 + $1.cpu } / Double(s.list.count)
            if g.kind == .app, s.list.count < Self.settleReadings || now.timeIntervalSince(s.list[0].at) < Self.settleTime {
                unsettled.insert(g.id)
            }
            next[g.id] = s
        }
        samples = next
        return averages
    }
}
