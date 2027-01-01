import Foundation

/// Why an automatic clean is running now.
public enum AutoCleanTrigger: String, Codable, Sendable {
    /// The regular run of both halves, every `autoCleanHours`.
    case scheduled
    /// The app half's own run, every `AutoCleanPolicy.appSweepMinutes`, so an idle deadweight
    /// app is quit soon after it crosses `autoCleanIdleMinutes` rather than hours later.
    case appSweep
    /// An app sweep while memory is at the suggest line (or macOS reports pressure).
    case memoryTight
    /// Free space is on course to reach the disk alert line within `AutoCleanPolicy.forecastDays`.
    case diskForecast
    /// A heavy app was just opened while memory was filling: an app sweep right then, so the
    /// room is there before the new app needs it.
    case makeRoom
}

/// What one automatic clean should do.
public struct AutoCleanPlan: Equatable, Sendable {
    public var quitApps: Bool
    public var clearBuildFolders: Bool
    public var trigger: AutoCleanTrigger
}

/// When the last automatic cleans ran, per half, so an early memory clean doesn't hold
/// back the disk half or the other way round. Saved by the app between launches.
public struct AutoCleanClock: Codable, Equatable, Sendable {
    public var lastScheduled: Date?
    public var lastApps: Date?
    public var lastDisk: Date?
    public var lastMakeRoom: Date?

    public init(lastScheduled: Date? = nil, lastApps: Date? = nil, lastDisk: Date? = nil, lastMakeRoom: Date? = nil) {
        self.lastScheduled = lastScheduled; self.lastApps = lastApps; self.lastDisk = lastDisk; self.lastMakeRoom = lastMakeRoom
    }

    public mutating func ran(_ plan: AutoCleanPlan, at now: Date) {
        if plan.trigger == .scheduled { lastScheduled = now }
        // Making room has its own clock: it uses a lower size floor, so it doesn't stand in for a sweep.
        if plan.trigger == .makeRoom { lastMakeRoom = now; return }
        if plan.quitApps { lastApps = now }
        if plan.clearBuildFolders { lastDisk = now }
    }
}

/// Decides when RamClean cleans up by itself and what it may touch. It only ever picks
/// things it would already suggest, with stricter rules, because nobody is asked first:
/// apps marked deadweight that you haven't had in front for a while, and the build folders
/// of projects you stopped working on (rebuildable, and moved to the Trash, not deleted).
public struct AutoCleanPolicy {
    public var prefs: Preferences

    /// The app half runs this often. Looking for idle deadweight apps costs nothing (it's a
    /// filter over the list each check already makes), and the idle wait, not this, is what keeps
    /// it from quitting something you're coming back to. 15 minutes batches quits into few notices.
    public static let appSweepMinutes = 15.0
    /// An early disk clean (forecast) waits at least this long after the last one, so a disk
    /// that stays on course to fill isn't scanned and cleaned over and over.
    public static let earlyGap: TimeInterval = 3600
    /// The disk half runs early when the forecast says the alert line is this close.
    public static let forecastDays = 3.0

    /// Making room: at most this often, however many heavy apps open in a row.
    public static let makeRoomGap: TimeInterval = 600
    /// An app counts as heavy when RamClean last saw it using this much (or it's a work tool).
    public static let heavyMB = 1024.0
    /// Making room also takes idle deadweight apps smaller than `minAppMemoryMB`, down to this:
    /// several small ones add up when room is needed now.
    public static let makeRoomMinMB = 100.0
    /// It runs when memory used is within this many points of the suggest line (or macOS reports pressure).
    public static let makeRoomMargin = 15.0

    public init(prefs: Preferences) { self.prefs = prefs }

    /// Whether an app that just opened is worth making room for: a work tool, or one last seen
    /// using `heavyMB` or more.
    public func isHeavy(bundleID: String?, lastSeenMB: Double?) -> Bool {
        prefs.matches(prefs.workTools, bundleID) || (lastSeenMB ?? 0) >= Self.heavyMB
    }

    /// The plan for a heavy app that just opened, or nil: automatic clean must be on, memory
    /// filling, and the last time over `makeRoomGap` ago. The idle wait is NOT shortened for this:
    /// in the owner's answers, quits at 20–45 minutes idle were regretted about 1 time in 3.
    public func makeRoom(heavy: Bool, clock: AutoCleanClock, system: SystemSnapshot, now: Date) -> AutoCleanPlan? {
        guard prefs.autoCleanEnabled, heavy else { return nil }
        if let last = clock.lastMakeRoom, now.timeIntervalSince(last) < Self.makeRoomGap { return nil }
        let filling = system.pressure != .normal
            || system.memoryUsedFraction * 100 >= prefs.memoryTriggerPercent - Self.makeRoomMargin
        return filling ? AutoCleanPlan(quitApps: true, clearBuildFolders: false, trigger: .makeRoom) : nil
    }

    /// What to do now, or nil. A scheduled run does both halves; between runs, the app half
    /// sweeps every `appSweepMinutes` and a disk forecast brings the disk half forward.
    public func due(clock: AutoCleanClock, system: SystemSnapshot, diskFullInDays: Double?, now: Date) -> AutoCleanPlan? {
        guard prefs.autoCleanEnabled else { return nil }
        let every = max(1, prefs.autoCleanHours) * 3600
        if clock.lastScheduled.map({ now.timeIntervalSince($0) >= every }) ?? true {
            return AutoCleanPlan(quitApps: true, clearBuildFolders: true, trigger: .scheduled)
        }
        func rested(_ last: Date?, _ gap: TimeInterval) -> Bool { last.map { now.timeIntervalSince($0) >= gap } ?? true }
        if rested(clock.lastApps, Self.appSweepMinutes * 60) {
            let tight = SuggestionPolicy(prefs: prefs).memoryIsTight(system)
            return AutoCleanPlan(quitApps: true, clearBuildFolders: false, trigger: tight ? .memoryTight : .appSweep)
        }
        if let days = diskFullInDays, days <= Self.forecastDays, rested(clock.lastDisk, Self.earlyGap) {
            return AutoCleanPlan(quitApps: false, clearBuildFolders: true, trigger: .diskForecast)
        }
        return nil
    }

    /// Apps it may quit with nobody asked: Dock apps judged deadweight (which already rules out
    /// every protected app: in front, playing audio, building, hosting Claude, always keep, used
    /// recently), not in front for `autoCleanIdleMinutes`, and big enough to be worth it.
    /// The app checks for unsaved changes just before quitting, since that needs Accessibility.
    /// Making room passes its lower size floor and the app it's making room for.
    public func appsToQuit(_ assessments: [Assessment], minMB: Double? = nil, excluding: String? = nil) -> [Assessment] {
        let floor = min(minMB ?? prefs.minAppMemoryMB, prefs.minAppMemoryMB)
        return assessments.filter { a in
            a.group.kind == .app && a.verdict == .deadweight && a.group.habitKey != excluding
                && a.features.minutesSinceActive >= prefs.autoCleanIdleMinutes
                && a.group.memoryMB >= floor
        }
        .sorted { $0.group.memoryBytes > $1.group.memoryBytes }
    }

    /// Build and dependency folders of projects untouched for `activeDays`, with no caution:
    /// the same ones "Select All Safe" ticks in that section. They come back with a build or
    /// an install, and go to the Trash, so nothing is lost. Each folder is looked at again
    /// right before: one that's gone, or was written to within `activeDays` (a build started
    /// since the scan), is left alone.
    public func foldersToTrash(_ report: DiskReport, now: Date) -> [DiskItem] {
        report.safeToClear.filter { item in
            guard item.kind == .buildArtifact,
                  let values = try? URL(fileURLWithPath: item.path).resourceValues(forKeys: [.contentModificationDateKey]),
                  let written = values.contentModificationDate else { return false }
            return now.timeIntervalSince(written) >= prefs.activeDays * 86_400
        }
    }
}

/// The one notification after an automatic clean.
public enum AutoCleanSummary {
    /// Nil when nothing was done, so a run that found nothing stays quiet.
    public static func text(quit: [(name: String, bytes: UInt64)], trashed: [DiskItem],
                            trigger: AutoCleanTrigger, madeRoomFor: String? = nil) -> (title: String, body: String)? {
        guard !quit.isEmpty || !trashed.isEmpty else { return nil }
        let memory = quit.reduce(UInt64(0)) { $0 + $1.bytes }
        let disk = trashed.reduce(Int64(0)) { $0 + max(0, $1.bytes ?? 0) }
        var freed: [String] = []
        if memory > 0 { freed.append("\(ByteCountFormatter.string(fromByteCount: Int64(clamping: memory), countStyle: .memory)) of memory") }
        if disk > 0 { freed.append("\(HumanFormat.bytes(UInt64(disk))) of disk") }
        let title = freed.isEmpty ? "Cleaned up" : "Freed " + freed.joined(separator: " and ")
        var parts: [String] = []
        if !quit.isEmpty { parts.append("Quit " + list(quit.map(\.name)) + " (idle, marked deadweight)") }
        if !trashed.isEmpty {
            let n = trashed.count
            parts.append("moved \(n) old project build folder\(n == 1 ? "" : "s") to the Trash")
        }
        var body = parts.joined(separator: "; ")
        body = body.prefix(1).uppercased() + body.dropFirst() + "."
        switch trigger {
        case .scheduled, .appSweep: break
        case .memoryTight: body = "Memory was getting tight. " + body
        case .diskForecast: body = "The disk was on course to fill. " + body
        case .makeRoom: body = "Made room for \(madeRoomFor ?? "the app you opened"). " + body
        }
        return (title, body)
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        case 3: return "\(names[0]), \(names[1]) and \(names[2])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more"
        }
    }
}
