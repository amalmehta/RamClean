import Darwin
import Foundation

public enum MemoryPressure: Int, Codable, Sendable {
    case normal = 1, warning = 2, critical = 4

    public var label: String {
        switch self {
        case .normal: return "Normal"
        case .warning: return "Elevated"
        case .critical: return "Critical"
        }
    }
}

/// Whole-machine numbers: RAM, swap, memory pressure, total CPU and free disk.
public struct SystemSnapshot: Sendable, Equatable {
    public var totalMemory: UInt64
    public var usedMemory: UInt64
    public var compressedMemory: UInt64
    public var swapUsed: UInt64
    public var pressure: MemoryPressure
    /// 0–100 across all cores.
    public var cpuPercent: Double
    public var diskTotal: Int64
    public var diskFree: Int64

    public init(totalMemory: UInt64, usedMemory: UInt64, compressedMemory: UInt64 = 0, swapUsed: UInt64 = 0,
                pressure: MemoryPressure = .normal, cpuPercent: Double = 0, diskTotal: Int64 = 1, diskFree: Int64 = 1) {
        self.totalMemory = totalMemory; self.usedMemory = usedMemory; self.compressedMemory = compressedMemory
        self.swapUsed = swapUsed; self.pressure = pressure; self.cpuPercent = cpuPercent
        self.diskTotal = diskTotal; self.diskFree = diskFree
    }

    public var memoryUsedFraction: Double {
        totalMemory == 0 ? 0 : min(1, Double(usedMemory) / Double(totalMemory))
    }
    public var diskFreeFraction: Double {
        diskTotal <= 0 ? 1 : Double(diskFree) / Double(diskTotal)
    }
}

/// Free disk space as Finder and Activity Monitor count it ("available for important usage",
/// which includes space macOS can purge), without paying for that figure on every check.
/// Asking for it costs about 22 ms of CPU (2026-12-14, this Intel Mac); plain free space from
/// `statfs` costs under 0.1 ms. So the costly figure is read every few minutes and, in between,
/// moved by however much plain free space changed: a download or a Trash empty shows up at once.
public struct DiskFreeTracker: Sendable {
    public var refreshInterval: TimeInterval
    private var anchor: (at: TimeInterval, important: Int64, plain: Int64)?

    public init(refreshInterval: TimeInterval = 300) { self.refreshInterval = refreshInterval }

    /// - Parameters:
    ///   - plain: free bytes from `statfs`, read every time.
    ///   - now: seconds on any steady clock.
    ///   - important: reads the costly figure; called only when it's due (nil if it failed).
    public mutating func free(plain: Int64, now: TimeInterval, important: () -> Int64?) -> Int64 {
        if anchor == nil || now - anchor!.at >= refreshInterval || now < anchor!.at {
            if let value = important() { anchor = (now, value, plain) } else if anchor == nil { return plain }
        }
        guard let a = anchor else { return plain }
        return max(0, a.important + (plain - a.plain))
    }
}

/// Asks a slow question on its own queue, so the caller never waits for the answer.
///
/// `take()` hands over an answer that has arrived since it was last asked, once, and otherwise
/// returns nil at once, starting the question if it isn't already being asked. A question that
/// never comes back costs one waiting thread and is never asked twice at the same time.
///
/// Why: the free-space figure Finder shows comes from macOS's `deleted` service. On a Mac
/// working flat out it can take minutes to answer, and while a check waited for it RamClean
/// checked nothing at all, just when it was needed (2026-12-31: no checks for over four minutes).
public final class BackgroundRead<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var asking = false
    private var arrived: Value?
    private let queue: DispatchQueue
    private let read: @Sendable () -> Value?

    public init(queue: DispatchQueue = .global(qos: .utility), read: @escaping @Sendable () -> Value?) {
        self.queue = queue; self.read = read
    }

    public func take() -> Value? {
        lock.lock(); defer { lock.unlock() }
        if let value = arrived { arrived = nil; return value }
        guard !asking else { return nil }
        asking = true
        queue.async { [self] in
            let value = read()
            lock.lock(); arrived = value; asking = false; lock.unlock()
        }
        return nil
    }
}

public final class SystemSampler {
    private var lastTicks: [UInt32]?
    private var diskFree = DiskFreeTracker()
    /// Free space counting what macOS can purge: slow to ask for, so never waited on.
    private let importantSpace = BackgroundRead<Int64> {
        try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    public init() {}

    /// `disk`: also read free space. Without it the disk figures are placeholders.
    public func sample(disk: Bool = true) -> SystemSnapshot {
        let host = mach_host_self()
        var pageSize: vm_size_t = 0
        host_page_size(host, &pageSize)
        let page = UInt64(pageSize)

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var used: UInt64 = 0, compressed: UInt64 = 0
        if kr == KERN_SUCCESS {
            // Matches Activity Monitor's "Memory Used": app memory + wired + compressed.
            let app = UInt64(stats.internal_page_count) - min(UInt64(stats.internal_page_count), UInt64(stats.purgeable_count))
            compressed = UInt64(stats.compressor_page_count) * page
            used = (app + UInt64(stats.wire_count)) * page + compressed
        }

        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)

        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)

        var diskTotal: Int64 = 1, diskFree: Int64 = 1
        var fs = statfs()
        if disk, statfs("/", &fs) == 0 {
            diskTotal = Int64(fs.f_blocks) * Int64(fs.f_bsize)
            let plain = Int64(fs.f_bavail) * Int64(fs.f_bsize)
            // Until the slow figure arrives this is plain free space, a little under Finder's.
            diskFree = self.diskFree.free(plain: plain, now: Double(DispatchTime.now().uptimeNanoseconds) / 1e9) {
                importantSpace.take()
            }
        }

        return SystemSnapshot(
            totalMemory: ProcessInfo.processInfo.physicalMemory,
            usedMemory: used, compressedMemory: compressed, swapUsed: swap.xsu_used,
            pressure: MemoryPressure(rawValue: Int(level)) ?? .normal,
            cpuPercent: cpuPercent(host), diskTotal: diskTotal, diskFree: diskFree)
    }

    private func cpuPercent(_ host: mach_port_t) -> Double {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let t = load.cpu_ticks
        let ticks = [t.0, t.1, t.2, t.3] // user, system, idle, nice
        defer { lastTicks = ticks }
        guard let prev = lastTicks else { return 0 }
        let d = zip(ticks, prev).map { Double($0 &- $1) }
        let total = d.reduce(0, +)
        return total > 0 ? (total - d[2]) / total * 100 : 0
    }
}
