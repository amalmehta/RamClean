import Darwin
import Foundation

/// One process, as seen in one sample.
public struct ProcessSnapshot: Sendable, Equatable {
    public var pid: Int32
    public var ppid: Int32
    public var uid: UInt32
    public var name: String
    public var path: String
    public var footprintBytes: UInt64
    /// Percent of one core used since the previous sample (0 on the first sample). A process
    /// started since then gets its average over its short life, so a compile step that began
    /// a few seconds ago doesn't read as idle.
    public var cpuPercent: Double
    /// True when the process has a controlling terminal (it was started from a shell).
    public var hasTTY: Bool

    public init(pid: Int32, ppid: Int32, uid: UInt32 = 501, name: String, path: String,
                footprintBytes: UInt64, cpuPercent: Double = 0, hasTTY: Bool = false) {
        self.pid = pid; self.ppid = ppid; self.uid = uid; self.name = name; self.path = path
        self.footprintBytes = footprintBytes; self.cpuPercent = cpuPercent; self.hasTTY = hasTTY
    }
}

/// Reads every process this user can see through libproc. Processes owned by other
/// users (root daemons) can't be read without privileges and are skipped; they
/// can't be quit by RamClean anyway.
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
    /// `pbi_name` (32 bytes) then `pbi_comm` (16) as they came from the kernel, to notice an
    /// `exec` under the same pid: a shell that runs `exec claude` keeps its pid and start time.
    private typealias RawName = (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
    private var known: [Int32: Known] = [:]
    /// Path lookups on the last check (for tests and benchmarks).
    public private(set) var pathLookups = 0
    private var lastSampleNs: UInt64 = 0
    private let numer: UInt64
    private let denom: UInt64

    public init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        numer = UInt64(tb.numer); denom = UInt64(max(tb.denom, 1))
    }

    public func sample() -> [ProcessSnapshot] {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = lastSampleNs == 0 ? 0 : now - lastSampleNs
        let wallNow = Date().timeIntervalSince1970
        lastSampleNs = now

        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 128)
        let count = pids.withUnsafeMutableBytes { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard count > 0 else { return [] }

        var result: [ProcessSnapshot] = []
        var marks: [Int32: Known] = [:]
        marks.reserveCapacity(Int(count))
        var lookups = 0
        result.reserveCapacity(Int(count))
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        freshReads = 0
        for pid in pids.prefix(Int(count)) where pid > 0 {
            if let k = known[pid], let snapshot = k.resting, Double(now - k.readNs) / 1e9 < Self.restingInterval - 1 {
                marks[pid] = k
                result.append(snapshot)
                continue
            }
            freshReads += 1
            var bsd = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize else { continue }

            var ru = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &ru) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard rc == 0 else { continue }

            let rawName = Self.rawName(&bsd)
            let prev = known[pid]
            let start = UInt64(bsd.pbi_start_tvsec) &* 1_000_000 &+ UInt64(bsd.pbi_start_tvusec)
            let same = prev.map { $0.start == start && Self.equal($0.rawName, rawName) } ?? false
            let name: String, path: String
            if same, let prev {
                name = prev.name; path = prev.path
            } else {
                lookups += 1
                let plen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                path = plen > 0 ? String(cString: pathBuf) : ""
                var n = Self.string(from: &bsd.pbi_name)
                if n.isEmpty { n = Self.string(from: &bsd.pbi_comm) }
                name = n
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
                pid: pid, ppid: Int32(bsd.pbi_ppid), uid: bsd.pbi_uid, name: name, path: path,
                footprintBytes: ru.ri_phys_footprint, cpuPercent: cpuPercent,
                hasTTY: (bsd.pbi_flags & 0x2) != 0 // PROC_FLAG_CONTROLT
            )
            // Not on its first reading, which has no CPU figure to keep yet.
            let rests = same && elapsed > 0 && !snapshot.hasTTY && Self.isSystemService(path)
            marks[pid] = Known(start: start, rawName: rawName, name: name, path: path, cpuNs: cpuNs, readNs: now,
                               resting: rests ? snapshot : nil)
            result.append(snapshot)
        }
        known = marks
        pathLookups = lookups
        return result
    }

    /// Part of macOS and not inside an app (Finder and Safari are apps under /System too).
    static func isSystemService(_ path: String) -> Bool {
        (path.hasPrefix("/System/Library/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/"))
            && AppGrouper.bundlePath(for: path) == nil
    }

    private static func rawName(_ bsd: inout proc_bsdinfo) -> RawName {
        var r: RawName = (0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &r) { dst in
            withUnsafeBytes(of: &bsd.pbi_name) { dst.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: min($0.count, 32)) }
            withUnsafeBytes(of: &bsd.pbi_comm) { (dst.baseAddress! + 32).copyMemory(from: $0.baseAddress!, byteCount: min($0.count, 16)) }
        }
        return r
    }

    private static func equal(_ a: RawName, _ b: RawName) -> Bool {
        a.0 == b.0 && a.1 == b.1 && a.2 == b.2 && a.3 == b.3 && a.4 == b.4 && a.5 == b.5
    }

    private static func string<T>(from tuple: inout T) -> String {
        withUnsafeBytes(of: &tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
