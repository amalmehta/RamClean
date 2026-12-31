import Darwin
import Foundation

/// One process, as seen in one sample.
public struct ProcessSnapshot: Sendable, Equatable {
    public var pid: Int32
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
/// One `sysctl` lists them all with their parent, start time, short name and terminal flag, so
/// each process costs one more call (its memory and CPU time) instead of two, and other users'
/// processes, a third of the total, cost none. Back to back with asking about each pid, the read
/// took about 10% less CPU (9.2 → 8.2 ms for 930 processes, 2026-12-31); the memory call that's
/// left is most of it.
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

    /// Every process of this user, in a buffer the caller frees. Sized from the last check's count;
    /// asks the kernel how much is needed the first time, or when the list has outgrown that.
    private func processList() -> (list: UnsafeMutablePointer<kinfo_proc>, count: Int)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        let stride = MemoryLayout<kinfo_proc>.stride
        var capacity = lastCount > 0 ? lastCount + 128 : 0
        for _ in 0..<4 {
            if capacity == 0 {
                var needed = 0
                guard sysctl(&mib, 4, nil, &needed, nil, 0) == 0, needed > 0 else { return nil }
                capacity = needed / stride + 128
            }
            let list = UnsafeMutablePointer<kinfo_proc>.allocate(capacity: capacity)
            var length = capacity * stride
            let ok = sysctl(&mib, 4, list, &length, nil, 0) == 0
            // A full buffer may have been cut short, whatever the result says.
            if ok, length / stride < capacity { return (list, length / stride) }
            let tooSmall = ok || errno == ENOMEM
            list.deallocate()
            guard tooSmall else { return nil }
            capacity = 0
        }
        return nil
    }

    public func sample() -> [ProcessSnapshot] {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = lastSampleNs == 0 ? 0 : now - lastSampleNs
        let wallNow = Date().timeIntervalSince1970
        lastSampleNs = now

        guard let (list, count) = processList() else { return [] }
        defer { list.deallocate() }
        lastCount = count

        var result: [ProcessSnapshot] = []
        var marks: [Int32: Known] = [:]
        marks.reserveCapacity(count)
        var lookups = 0
        result.reserveCapacity(count)
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        freshReads = 0
        for i in 0..<count {
            let entry = list + i
            let pid = entry.pointee.kp_proc.p_pid
            guard pid > 0 else { continue }
            let prev = known[pid]
            if let k = prev, let snapshot = k.resting, Double(now - k.readNs) / 1e9 < Self.restingInterval - 1 {
                marks[pid] = k
                result.append(snapshot)
                continue
            }
            freshReads += 1

            var ru = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &ru) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }

            let rawName: RawName = withUnsafeBytes(of: &entry.pointee.kp_proc.p_comm) {
                ($0.loadUnaligned(as: UInt64.self), $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
            }
            let started = entry.pointee.kp_proc.p_un.__p_starttime
            let start = UInt64(started.tv_sec) &* 1_000_000 &+ UInt64(started.tv_usec)
            let same = prev.map { $0.start == start && $0.rawName == rawName } ?? false
            let name: String, path: String, bundle: String?, isService: Bool
            if same, let prev {
                name = prev.name; path = prev.path; bundle = prev.bundle; isService = prev.isService
            } else {
                lookups += 1
                let plen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                path = plen > 0 ? String(cString: pathBuf) : ""
                // The long name (32 bytes) comes from libproc, once per process.
                var bsd = proc_bsdinfo()
                var n = ""
                if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize {
                    n = Self.string(from: &bsd.pbi_name)
                    if n.isEmpty { n = Self.string(from: &bsd.pbi_comm) }
                }
                if n.isEmpty { n = Self.string(from: &entry.pointee.kp_proc.p_comm) }
                name = n
                bundle = AppGrouper.bundlePath(for: path)
                isService = bundle == nil && Self.isSystemPath(path)
            }

            let cpuNs = (ru.ri_user_time + ru.ri_system_time) * numer / denom
            var cpuPercent = 0.0
            if elapsed > 0, let prev, prev.start == start, cpuNs >= prev.cpuNs {
                cpuPercent = Double(cpuNs - prev.cpuNs) / Double(max(now - prev.readNs, 1)) * 100
            } else if elapsed > 0 {
                let age = wallNow - (Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
                if age >= 0.5, age <= Double(elapsed) / 1e9 + 1 { cpuPercent = Double(cpuNs) / 1e9 / age * 100 }
            }
            let snapshot = ProcessSnapshot(
                pid: pid, ppid: entry.pointee.kp_eproc.e_ppid, uid: entry.pointee.kp_eproc.e_ucred.cr_uid,
                name: name, path: path, bundlePath: bundle,
                footprintBytes: ru.ri_phys_footprint, cpuPercent: cpuPercent,
                hasTTY: (entry.pointee.kp_proc.p_flag & P_CONTROLT) != 0
            )
            // Not on its first reading, which has no CPU figure to keep yet.
            let rests = same && elapsed > 0 && !snapshot.hasTTY && isService
            marks[pid] = Known(start: start, rawName: rawName, name: name, path: path, bundle: bundle, isService: isService,
                               cpuNs: cpuNs, readNs: now, resting: rests ? snapshot : nil)
            result.append(snapshot)
        }
        known = marks
        pathLookups = lookups
        return result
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
