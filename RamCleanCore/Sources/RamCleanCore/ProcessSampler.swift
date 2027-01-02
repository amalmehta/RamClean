import Darwin
import Foundation

/// One process, as seen in one sample.
public struct ProcessSnapshot: Sendable, Equatable {
    public var pid: Int32
    /// What started it. For something in a terminal, the nearest of your own processes above it:
    /// Terminal starts each shell through `login`, which is root's and so isn't in the sample.
    public var ppid: Int32
    public var uid: UInt32
    public var name: String
    public var path: String { didSet { bundlePath = AppGrouper.bundlePath(for: path) } }
    /// The outermost `.app` the binary lives in (`AppGrouper.bundlePath`), worked out when the
    /// path is set: grouping needs it for every process on every check, and paths don't change.
    public private(set) var bundlePath: String?
    public var footprintBytes: UInt64
    /// Percent of one core used since the previous sample (0 on the first sample). A process
    /// started since then gets its average over its short life, so a compile step that began
    /// a few seconds ago doesn't read as idle.
    public var cpuPercent: Double
    /// True when the process has a controlling terminal (it was started from a shell).
    public var hasTTY: Bool

    public init(pid: Int32, ppid: Int32, uid: UInt32 = 501, name: String, path: String,
                footprintBytes: UInt64, cpuPercent: Double = 0, hasTTY: Bool = false) {
        self.init(pid: pid, ppid: ppid, uid: uid, name: name, path: path, bundlePath: AppGrouper.bundlePath(for: path),
                  footprintBytes: footprintBytes, cpuPercent: cpuPercent, hasTTY: hasTTY)
    }

    /// For the sampler, which remembers each process's bundle path between checks.
    init(pid: Int32, ppid: Int32, uid: UInt32, name: String, path: String, bundlePath: String?,
         footprintBytes: UInt64, cpuPercent: Double, hasTTY: Bool) {
        self.pid = pid; self.ppid = ppid; self.uid = uid; self.name = name; self.path = path
        self.bundlePath = bundlePath
        self.footprintBytes = footprintBytes; self.cpuPercent = cpuPercent; self.hasTTY = hasTTY
    }
}

/// Reads every process this user owns. Processes owned by other users (root daemons) can't be
/// read without privileges; they can't be quit by RamClean anyway.
///
/// Each pid is asked for its parent, start time and name (`proc_pidinfo`), then its memory and
/// CPU time (`proc_pid_rusage`), which is most of the cost. Listing them all with one `sysctl`
/// was tried and taken out: see `processList`.
///
/// A process's path and name don't change while it runs, so they're read once and reused on
/// later checks (by pid, start time and kernel name, which `exec` changes). Of about 1,100
/// processes only the few started since the last check cost a path lookup and new strings.
public final class ProcessSampler {
    private struct Known {
        let start: UInt64
        let rawName: RawName
        let name: String
        let path: String
        let bundle: String?
        let isService: Bool
        let cpuNs: UInt64
        let readNs: UInt64
        /// The last reading of a macOS background process, reused for up to a minute.
        let resting: ProcessSnapshot?
    }
    /// macOS's own daemons and services, about half of all processes, are read this often. RamClean
    /// never suggests them; they only appear in the "shown, not suggested" list. Apps, anything
    /// in an app, developer tools and other people's agents are read on every check.
    public static let restingInterval: TimeInterval = 60
    /// Processes read afresh on the last check (for tests and benchmarks).
    public private(set) var freshReads = 0
    /// The kernel's short name (`p_comm`, 16 bytes) as it came, to notice an `exec` under the
    /// same pid: a shell that runs `exec claude` keeps its pid and start time.
    private typealias RawName = (UInt64, UInt64)
    private var known: [Int32: Known] = [:]
    /// Path lookups on the last check (for tests and benchmarks).
    public private(set) var pathLookups = 0
    private var lastSampleNs: UInt64 = 0
    private var lastCount = 0
    private let numer: UInt64
    private let denom: UInt64

    public init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        numer = UInt64(tb.numer); denom = UInt64(max(tb.denom, 1))
    }

    /// Every pid on the Mac. `proc_listallpids`, not `sysctl(KERN_PROC)`: the sysctl hands back the
    /// parent, start time and name in the same call and was a tenth cheaper, but on a Mac with
    /// processes stuck mid-exit it didn't return at all (2026-12-31: no answer after 8 s, and 15
    /// and 34 minutes in two test runs, while this call took 1 ms), and a check that never returns
    /// stops every later check.
    private func processList() -> [pid_t]? {
        var capacity = lastCount > 0 ? lastCount + 256 : 0
        for _ in 0..<4 {
            if capacity == 0 {
                let estimate = proc_listallpids(nil, 0)
                guard estimate > 0 else { return nil }
                capacity = Int(estimate) + 256
            }
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
            guard count > 0 else { return nil }
            // A full buffer may have been cut short.
            if Int(count) < capacity {
                pids.removeLast(capacity - Int(count))
                return pids
            }
            capacity = 0
        }
        return nil
    }

    public func sample() -> [ProcessSnapshot] {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = lastSampleNs == 0 ? 0 : now - lastSampleNs
        let wallNow = Date().timeIntervalSince1970
        lastSampleNs = now

        guard let pids = processList() else { return [] }
        let count = pids.count
        lastCount = count

        var result: [ProcessSnapshot] = []
        var marks: [Int32: Known] = [:]
        marks.reserveCapacity(count)
        var lookups = 0
        result.reserveCapacity(count)
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        freshReads = 0
        for pid in pids where pid > 0 {
            let prev = known[pid]
            if let k = prev, let snapshot = k.resting, Double(now - k.readNs) / 1e9 < Self.restingInterval - 1 {
                marks[pid] = k
                result.append(snapshot)
                continue
            }
            // Fails for other people's processes, which is how they're left out.
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else { continue }
            freshReads += 1

            var ru = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &ru) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }

            let rawName: RawName = withUnsafeBytes(of: &bsd.pbi_comm) {
                ($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
            let start = bsd.pbi_start_tvsec &* 1_000_000 &+ bsd.pbi_start_tvusec
            let same = prev.map { $0.start == start && $0.rawName == rawName } ?? false
            let name: String, path: String, bundle: String?, isService: Bool
            if same, let prev {
                name = prev.name; path = prev.path; bundle = prev.bundle; isService = prev.isService
            } else {
                lookups += 1
                let plen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                path = plen > 0 ? String(cString: pathBuf) : ""
                var n = Self.string(from: &bsd.pbi_name)
                if n.isEmpty { n = Self.string(from: &bsd.pbi_comm) }
                name = n
                bundle = AppGrouper.bundlePath(for: path)
                isService = bundle == nil && Self.isSystemPath(path)
            }

            let cpuNs = (ru.ri_user_time + ru.ri_system_time) * numer / denom
            var cpuPercent = 0.0
            if elapsed > 0, let prev, prev.start == start, cpuNs >= prev.cpuNs {
                cpuPercent = Double(cpuNs - prev.cpuNs) / Double(max(now - prev.readNs, 1)) * 100
            } else if elapsed > 0 {
                let age = wallNow - (Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000)
                if age >= 0.5, age <= Double(elapsed) / 1e9 + 1 { cpuPercent = Double(cpuNs) / 1e9 / age * 100 }
            }
            let snapshot = ProcessSnapshot(
                pid: pid, ppid: Int32(bsd.pbi_ppid), uid: bsd.pbi_uid,
                name: name, path: path, bundlePath: bundle,
                footprintBytes: ru.ri_phys_footprint, cpuPercent: cpuPercent,
                hasTTY: bsd.pbi_flags & UInt32(PROC_FLAG_CONTROLT) != 0
            )
            // Not on its first reading, which has no CPU figure to keep yet.
            let rests = same && elapsed > 0 && !snapshot.hasTTY && isService
            marks[pid] = Known(start: start, rawName: rawName, name: name, path: path, bundle: bundle, isService: isService,
                               cpuNs: cpuNs, readNs: now, resting: rests ? snapshot : nil)
            result.append(snapshot)
        }
        for i in result.indices where result[i].hasTTY && marks[result[i].ppid] == nil {
            result[i].ppid = Self.nearestOwn(above: result[i].ppid, isOwn: { marks[$0] != nil }, parent: Self.parent)
        }
        known = marks
        pathLookups = lookups
        return result
    }

    /// The first of your processes at or above `pid`, or `pid` itself when there's none.
    static func nearestOwn(above pid: Int32, isOwn: (Int32) -> Bool, parent: (Int32) -> Int32?) -> Int32 {
        var at = pid
        for _ in 0..<8 {
            guard at > 1 else { break }
            if isOwn(at) { return at }
            guard let up = parent(at) else { break }
            at = up
        }
        return pid
    }

    /// Works for other people's processes too, unlike the fuller `PROC_PIDTBSDINFO`.
    private static func parent(_ pid: Int32) -> Int32? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size ? Int32(bitPattern: info.pbsi_ppid) : nil
    }

    /// Part of macOS and not inside an app (Finder and Safari are apps under /System too).
    static func isSystemService(_ path: String) -> Bool {
        isSystemPath(path) && AppGrouper.bundlePath(for: path) == nil
    }

    private static func isSystemPath(_ path: String) -> Bool {
        path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/")
    }

    private static func string<T>(from tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
