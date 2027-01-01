import Darwin
import Foundation

/// One build that is working right now: a build driver and everything it started.
public struct BuildJob: Equatable, Sendable {
    /// The driver's pid.
    public var pid: Int32
    /// The driver's name, e.g. "xcodebuild".
    public var tool: String
    /// CPU of the driver and everything under it, in percent of one core.
    public var cpuPercent: Double
    /// The driver and everything under it in that sample, driver first.
    public var pids: [Int32]
    /// The folder the driver runs in, when it could be read.
    public var directory: String?
    /// When the driver started (seconds since 1970), when it could be read. Tells the oldest
    /// build from the newest, and this process from a later one that got the same pid.
    public var startedAt: Double?

    public init(pid: Int32, tool: String, cpuPercent: Double, pids: [Int32]? = nil, directory: String? = nil, startedAt: Double? = nil) {
        self.pid = pid; self.tool = tool; self.cpuPercent = cpuPercent; self.pids = pids ?? [pid]
        self.directory = directory; self.startedAt = startedAt
    }

    /// What to call the build in an alert: its project, else its tool.
    public var label: String { directory.flatMap(BuildLoad.projectName) ?? tool }
}

/// Counts the builds running at the same time. Several at once share the same cores, so each
/// one slows the others, and on a Mac that's already hot they all crawl (2026-12-31: ten Claude
/// Code sessions compiling Swift together held this Mac's CPU at 100% for over an hour).
public enum BuildLoad {
    /// Programs that run a whole build and start the compilers. One of these, with everything
    /// under it, is one build. Compilers alone aren't counted: a build runs many at once.
    /// Left out on purpose: `node`, `npm`, `go` and `docker`, which also run servers for hours.
    public static let drivers: Set<String> = [
        "xcodebuild", "XCBBuildService", "SWBBuildService", "swift-build", "swift-test",
        "cargo", "make", "gmake", "ninja", "cmake", "bazel",
    ]
    /// A build counts as working when it and its children use at least this much of one core.
    /// A driver waiting on a lock, or Xcode's build service sitting idle, uses almost none.
    public static let workingCPU = 10.0

    /// The builds working in this sample, busiest first. A driver started by another driver
    /// (`xcodebuild` starts `SWBBuildService`, `make` starts `cargo`) belongs to that build.
    public static func builds(in tree: ProcessTree, workingCPU: Double = workingCPU) -> [BuildJob] {
        var result: [BuildJob] = []
        for p in tree.processes where drivers.contains(p.name) && !hasDriverAbove(p, tree) {
            let pids = tree.descendants(of: [p.pid])
            let cpu = pids.reduce(0.0) { sum, pid in
                sum + (tree.index(pid).map { tree.processes[$0].cpuPercent } ?? 0)
            }
            if cpu >= workingCPU { result.append(BuildJob(pid: p.pid, tool: p.name, cpuPercent: cpu, pids: pids)) }
        }
        return result.sorted { ($0.cpuPercent, $1.pid) > ($1.cpuPercent, $0.pid) }
    }

    /// Walks up the parents, stopping after 64 in case a recycled pid made a loop.
    static func hasDriverAbove(_ p: ProcessSnapshot, _ tree: ProcessTree) -> Bool {
        var pid = p.ppid, steps = 0
        while pid > 1, steps < 64, let i = tree.index(pid) {
            let parent = tree.processes[i]
            if drivers.contains(parent.name) { return true }
            if parent.ppid == pid { return false }
            pid = parent.ppid; steps += 1
        }
        return false
    }

    /// The project a build folder belongs to: the folder's name, or for a Claude Code worktree
    /// (`Project/.claude/worktrees/name`) the project it was made from. Nil for `/` and the
    /// home folder, where Xcode's build service runs: that says nothing about the project.
    public static func projectName(_ directory: String) -> String? {
        var path = directory
        if let r = path.range(of: "/.claude/worktrees/") { path = String(path[..<r.lowerBound]) }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path != "/", path != NSHomeDirectory() else { return nil }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    /// Fills in each build's folder and start time. Asked only when an alert is about to go out
    /// or builds are about to be paused, for those few builds, never on every check.
    public static func withDetails(_ builds: [BuildJob], directory: (Int32) -> String? = workingDirectory,
                                   started: (Int32) -> Double? = startTime) -> [BuildJob] {
        builds.map { b in
            var b = b
            b.directory = b.directory ?? directory(b.pid)
            b.startedAt = b.startedAt ?? started(b.pid)
            return b
        }
    }

    /// When a process started, in seconds since 1970, or nil if it has gone or can't be read.
    public static func startTime(of pid: Int32) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    /// The folder a process is running in, or nil if it has gone or can't be read.
    public static func workingDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    /// "SparkForge ×3, RamClean ×2, Ridge Run": projects by how many builds each has, then by
    /// name, at most `limit` of them with the rest counted.
    public static func summary(_ builds: [BuildJob], limit: Int = 4) -> String {
        var counts: [String: Int] = [:]
        for b in builds { counts[b.label, default: 0] += 1 }
        let ordered = counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
        var parts = ordered.prefix(limit).map { $0.value > 1 ? "\($0.key) ×\($0.value)" : $0.key }
        let rest = ordered.dropFirst(limit).reduce(0) { $0 + $1.value }
        if rest > 0 { parts.append("\(rest) more") }
        return parts.joined(separator: ", ")
    }
}
