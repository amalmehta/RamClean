import Darwin
import Foundation
import IOKit.ps

/// Easing: an app burning CPU in the background is moved to macOS's background priority
/// instead of being asked about. It keeps running with its windows and tabs as they are, only
/// behind everything you're doing (efficiency cores on Apple silicon, lowest priority and
/// throttled disk access on Intel), and gets full speed back the moment you switch to it.
/// Nothing is quit and nothing is lost, so nobody is asked.
public enum Ease {
    /// Moves a process to background priority, as `taskpolicy -b -p` does. False when macOS
    /// refuses (another user's process) or the process is gone.
    @discardableResult
    public static func slow(_ pid: Int32) -> Bool {
        pid > 0 && setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG) == 0
    }

    /// Gives a process its normal priority back.
    @discardableResult
    public static func restore(_ pid: Int32) -> Bool {
        pid > 0 && setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0) == 0
    }

    /// The 1-minute load average divided by the number of cores: how many things want each
    /// core. Nil if macOS won't say.
    public static func loadPerCore() -> Double? {
        var load = [Double](repeating: 0, count: 1)
        guard getloadavg(&load, 1) == 1 else { return nil }
        return load[0] / Double(max(1, ProcessInfo.processInfo.activeProcessorCount))
    }

    /// True when background CPU costs more than usual: the Mac is on battery, in Low Power
    /// Mode, or hot enough that macOS is holding it back. Easing then starts at a lower line.
    public static func saving() -> Bool {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return true }
        if info.thermalState == .serious || info.thermalState == .critical { return true }
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        return IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? == kIOPMBatteryPowerKey
    }
}

/// Which apps are eased right now, and what to change after each check.
public struct EaseLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var name: String
        public var pids: Set<Int32>
        public var since: Date
        /// Its average CPU (% of one core) when it was eased.
        public var cpu: Double
    }

    /// What one check changed: processes to slow, processes to restore, and apps newly eased.
    public struct Change: Equatable, Sendable {
        public var slow: [Int32] = []
        public var restore: [Int32] = []
        public var started: [(key: String, entry: Entry)] = []
        public var ended: [String] = []
        public var isEmpty: Bool { slow.isEmpty && restore.isEmpty && started.isEmpty && ended.isEmpty }

        public static func == (a: Change, b: Change) -> Bool {
            a.slow == b.slow && a.restore == b.restore && a.ended == b.ended
                && a.started.map { $0.key } == b.started.map { $0.key } && a.started.map { $0.entry } == b.started.map { $0.entry }
        }
    }

    /// Eased apps by habit key.
    public private(set) var eased: [String: Entry] = [:]
    /// True while the Mac is overloaded: nothing is eased then, since at background priority
    /// an app would get almost no time at all and its sync or download would stall.
    /// Not saved: it's worked out again at the first check.
    public private(set) var backedOff = false
    private enum CodingKeys: String, CodingKey { case eased }

    /// Easing backs off when this many things want each core (1-minute load average per core)...
    public static let backOffLoad = 2.0
    /// ...and comes back once it's under this, so it doesn't flip at the line.
    public static let resumeLoad = 1.5
    /// On battery, in Low Power Mode or when hot, an app is eased at this share of the CPU-hog line.
    public static let savingShare = 0.5

    /// The average CPU (% of one core) at which an app is eased.
    public static func line(prefs: Preferences, saving: Bool) -> Double {
        saving ? prefs.cpuHogPercent * savingShare : prefs.cpuHogPercent
    }

    public init() {}

    public var keys: Set<String> { Set(eased.keys) }
    public var allPIDs: [Int32] { eased.values.flatMap(\.pids).sorted() }

    /// An app may be eased when nothing protects it (so it isn't in front, wasn't used in the
    /// last `recentUseMinutes`, isn't building, playing audio, keeping the Mac awake, running
    /// terminal work, a busy work tool or on your always-keep list), it has a Dock icon, and its
    /// average CPU over the last few checks is at or over the CPU-hog line (half of it when `saving`).
    public static func shouldEase(_ a: Assessment, prefs: Preferences, saving: Bool = false) -> Bool {
        guard prefs.easeEnabled, a.group.kind == .app else { return false }
        if case .protected = a.verdict { return false }
        return a.cpuSettled && a.cpuAverage >= line(prefs: prefs, saving: saving)
    }

    /// An eased app stays eased while it's out of the way, however little CPU it then gets (being
    /// slowed is why it dropped). It's restored once anything protects it: you switch to it, it
    /// starts playing audio or building, or you add it to always keep. Also when easing is off.
    static func shouldRestore(_ a: Assessment, prefs: Preferences) -> Bool {
        guard prefs.easeEnabled else { return true }
        if case .protected = a.verdict { return true }
        return false
    }

    /// Call once per check with every assessment. Returns what to do; the ledger is already updated.
    /// `loadPerCore` is `Ease.loadPerCore()`: at `backOffLoad` or more every eased app is restored
    /// and none is eased, until it drops under `resumeLoad`. `saving` is `Ease.saving()`: it only
    /// lowers the line for easing; an app eased on battery stays eased when you plug in, until
    /// you switch to it.
    public mutating func update(_ assessments: [Assessment], prefs: Preferences, loadPerCore: Double = 0, saving: Bool = false, now: Date) -> Change {
        backedOff = loadPerCore >= Self.backOffLoad || (backedOff && loadPerCore >= Self.resumeLoad)
        var prefs = prefs
        if backedOff { prefs.easeEnabled = false }
        var change = Change()
        var byKey: [String: Assessment] = [:]
        for a in assessments where a.group.kind == .app { byKey[a.group.habitKey] = a }
        for (key, entry) in eased {
            guard let a = byKey[key] else {
                // It quit. Its processes are gone, so there's nothing to restore.
                eased[key] = nil
                change.ended.append(key)
                continue
            }
            if Self.shouldRestore(a, prefs: prefs) {
                change.restore += entry.pids.union(a.group.pids).sorted()
                eased[key] = nil
                change.ended.append(key)
            } else {
                // Helpers started since (a new browser tab's process) join the rest.
                let current = Set(a.group.pids)
                let new = current.subtracting(entry.pids)
                change.slow += new.sorted()
                eased[key]?.pids = current
            }
        }
        for a in assessments where eased[a.group.habitKey] == nil && Self.shouldEase(a, prefs: prefs, saving: saving) {
            let entry = Entry(name: a.group.name, pids: Set(a.group.pids), since: now, cpu: a.cpuAverage)
            eased[a.group.habitKey] = entry
            change.slow += a.group.pids.sorted()
            change.started.append((a.group.habitKey, entry))
        }
        change.ended.sort()
        return change
    }

    /// Takes one app out (you just switched to it). Returns its processes, to restore now
    /// rather than at the next check.
    public mutating func remove(_ key: String) -> [Int32] {
        guard let entry = eased.removeValue(forKey: key) else { return [] }
        return entry.pids.sorted()
    }

    /// Takes every app out (RamClean is quitting, or easing was turned off).
    public mutating func removeAll() -> [Int32] {
        defer { eased = [:] }
        return allPIDs
    }

    /// The Activity Log line for an app that was just eased.
    public static func detail(cpu: Double) -> String {
        "Using \(Int(cpu.rounded()))% CPU in the background, so it now runs behind everything else. Full speed again when you switch to it."
    }
}
