/// Who started whom, for one sample. Built once per check and shared by grouping and the busy
/// check, which each used to build their own. Holds positions rather than copies: copying a
/// thousand snapshots into a dictionary retains two strings for each.
public struct ProcessTree: Sendable {
    public let processes: [ProcessSnapshot]
    private var indexByPID: [Int32: Int] = [:]
    private var children: [Int32: [Int32]] = [:]

    public init(_ processes: [ProcessSnapshot]) {
        self.processes = processes
        indexByPID.reserveCapacity(processes.count)
        children.reserveCapacity(processes.count / 2)
        for (i, p) in processes.enumerated() {
            if indexByPID[p.pid] == nil { indexByPID[p.pid] = i }
            if p.ppid != p.pid { children[p.ppid, default: []].append(p.pid) }
        }
    }

    func index(_ pid: Int32) -> Int? { indexByPID[pid] }

    /// The pids and everything started under them, roots first. Capped, in case of a cycle
    /// from a recycled pid.
    func descendants(of roots: [Int32]) -> [Int32] {
        var seen = Set<Int32>()
        var queue = roots.filter { $0 > 1 }
        var order: [Int32] = []
        var i = 0
        while i < queue.count, order.count < 4096 {
            let pid = queue[i]; i += 1
            guard seen.insert(pid).inserted else { continue }
            order.append(pid)
            if let c = children[pid] { queue.append(contentsOf: c) }
        }
        return order
    }
}
