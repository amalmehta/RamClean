import Foundation

/// Every setting in one place. The Settings window edits this; the engine reads it.
public struct Preferences: Codable, Equatable, Sendable {
    /// Seconds between checks.
    public var checkInterval: Double = 15
    public var notificationsEnabled = true
    /// A summary of last week on Monday morning.
    public var weeklySummaryEnabled = true
    /// Only suggest quitting when memory used is at least this percent (or pressure is elevated).
    public var memoryTriggerPercent: Double = 80
    /// Ignore apps smaller than this.
    public var minAppMemoryMB: Double = 400
    /// An app counts as deadweight when the model's score is at least this.
    public var deadweightThreshold: Double = 0.7
    /// Apps you used within this many minutes are protected.
    public var recentUseMinutes: Double = 20
    /// Don't ask about the same app again for this many hours.
    public var cooldownHours: Double = 4
    /// Minimum minutes between any two suggestions.
    public var minMinutesBetweenNotifications: Double = 10
    /// An idle app above this CPU (avg, % of one core) is worth suggesting even if memory is fine.
    public var cpuHogPercent: Double = 60
    /// A work tool above this CPU (avg) is treated as busy — building, generating, compiling.
    public var busyCPUPercent: Double = 15
    public var protectBusyWorkTools = true
    public var includeMenuBarApps = false
    /// Threshold alerts: notify when a resource crosses its line, with what to quit, clear or move.
    public var alertsEnabled = true
    public var memoryAlertPercent: Double = 85
    public var cpuAlertPercent: Double = 97
    /// CPU has to stay over its line this long before alerting.
    public var cpuAlertMinutes: Double = 2
    /// More builds than this working together, while CPU is over its line, is "too many builds
    /// at once": the CPU alert then names the projects building instead of apps to quit.
    public var maxBuildsAtOnce: Double = 3
    public var diskAlertUsedPercent: Double = 99
    /// While a resource stays over its line, alert again at most this often.
    public var alertRepeatMinutes: Double = 60
    /// Not opened in this many days = no use anymore (apps, downloads, files to move off the Mac).
    public var staleDays: Double = 90
    /// Projects and files touched within this many days are active work and never suggested.
    public var activeDays: Double = 30
    /// Seconds to wait after a polite quit before offering Force Quit.
    public var forceQuitAfterSeconds: Double = 10
    /// Clean up by itself: quit idle deadweight apps and trash old projects' build folders.
    /// Off until you turn it on, since it acts without asking.
    public var autoCleanEnabled = false
    /// Hours between full automatic cleans, the build-folder half included (the app half also
    /// sweeps every `AutoCleanPolicy.appSweepMinutes`; a disk forecast can bring the folders forward).
    public var autoCleanHours: Double = 6
    /// An app must have been out of front this long before it's quit automatically.
    public var autoCleanIdleMinutes: Double = 60
    /// Slow down apps burning CPU in the background (background priority) instead of asking about
    /// them; full speed again when you switch to one. Off until you turn it on.
    public var easeEnabled = false
    /// While you're away, restart apps whose memory has swollen (see `AwayRestartPolicy`). Off
    /// until you turn it on.
    public var restartSwollenWhileAway = false
    /// Tell you when an app has stopped responding for a few minutes (see `StuckWatch`). Off
    /// until you turn it on.
    public var noticeStuckApps = false
    /// While an app is using the microphone (a call, a recording), questions wait (see `CallHold`).
    public var holdQuestionsOnCalls = true
    /// Which one-time moves of saved settings have run (see `migrate`). Saved settings from
    /// before this field existed read as 0.
    public var revision = Preferences.currentRevision
    public static let currentRevision = 1
    public var alwaysKeep: [String] = []
    /// Bundle IDs treated as work tools. A trailing "*" matches a prefix.
    public var workTools: [String] = Preferences.defaultWorkTools

    public init() {}

    public static let defaultWorkTools = [
        "com.apple.dt.Xcode", "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "com.github.wez.wezterm",
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
        "com.anthropic.claudefordesktop", "com.openai.chat", "com.docker.docker",
        "com.jetbrains.*", "com.google.android.studio", "com.sublimetext.*", "dev.zed.Zed",
    ]

    public func matches(_ list: [String], _ bundleID: String?) -> Bool {
        guard let id = bundleID else { return false }
        return list.contains { entry in
            entry.hasSuffix("*") ? id.hasPrefix(String(entry.dropLast())) : entry == id
        }
    }

    // Decode tolerantly so adding a setting never wipes the user's existing ones.
    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ cur: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)).flatMap { $0 } ?? cur }
        checkInterval = v(.checkInterval, checkInterval)
        notificationsEnabled = v(.notificationsEnabled, notificationsEnabled)
        weeklySummaryEnabled = v(.weeklySummaryEnabled, weeklySummaryEnabled)
        memoryTriggerPercent = v(.memoryTriggerPercent, memoryTriggerPercent)
        minAppMemoryMB = v(.minAppMemoryMB, minAppMemoryMB)
        deadweightThreshold = v(.deadweightThreshold, deadweightThreshold)
        recentUseMinutes = v(.recentUseMinutes, recentUseMinutes)
        cooldownHours = v(.cooldownHours, cooldownHours)
        minMinutesBetweenNotifications = v(.minMinutesBetweenNotifications, minMinutesBetweenNotifications)
        cpuHogPercent = v(.cpuHogPercent, cpuHogPercent)
        busyCPUPercent = v(.busyCPUPercent, busyCPUPercent)
        protectBusyWorkTools = v(.protectBusyWorkTools, protectBusyWorkTools)
        includeMenuBarApps = v(.includeMenuBarApps, includeMenuBarApps)
        alertsEnabled = v(.alertsEnabled, alertsEnabled)
        memoryAlertPercent = v(.memoryAlertPercent, memoryAlertPercent)
        cpuAlertPercent = v(.cpuAlertPercent, cpuAlertPercent)
        cpuAlertMinutes = v(.cpuAlertMinutes, cpuAlertMinutes)
        maxBuildsAtOnce = v(.maxBuildsAtOnce, maxBuildsAtOnce)
        diskAlertUsedPercent = v(.diskAlertUsedPercent, diskAlertUsedPercent)
        alertRepeatMinutes = v(.alertRepeatMinutes, alertRepeatMinutes)
        staleDays = v(.staleDays, staleDays)
        activeDays = v(.activeDays, activeDays)
        forceQuitAfterSeconds = v(.forceQuitAfterSeconds, forceQuitAfterSeconds)
        autoCleanEnabled = v(.autoCleanEnabled, autoCleanEnabled)
        autoCleanHours = v(.autoCleanHours, autoCleanHours)
        autoCleanIdleMinutes = v(.autoCleanIdleMinutes, autoCleanIdleMinutes)
        easeEnabled = v(.easeEnabled, easeEnabled)
        restartSwollenWhileAway = v(.restartSwollenWhileAway, restartSwollenWhileAway)
        noticeStuckApps = v(.noticeStuckApps, noticeStuckApps)
        holdQuestionsOnCalls = v(.holdQuestionsOnCalls, holdQuestionsOnCalls)
        alwaysKeep = v(.alwaysKeep, alwaysKeep)
        workTools = v(.workTools, workTools)
        revision = (try? c.decodeIfPresent(Int.self, forKey: .revision)).flatMap { $0 } ?? 0
        migrate()
    }

    /// Moves saved values that are still an old default to the new default, once, so a change of
    /// default reaches people who already have RamClean. Values someone picked stay as they are.
    mutating func migrate() {
        if revision < 1 {
            // 2026-12-07: the automatic clean's idle wait went from 2 hours to 1. There was no
            // control for it before this, so a saved 120 can only be the old default.
            if autoCleanIdleMinutes == 120 { autoCleanIdleMinutes = 60 }
        }
        revision = Self.currentRevision
    }
}
