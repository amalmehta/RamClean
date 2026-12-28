import Darwin

/// RamClean's own memory, as Activity Monitor's "Memory" column counts it.
public enum MemoryFootprint {
    /// The process's physical footprint in bytes, or nil if the kernel won't say.
    public static func current() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// Asks malloc to hand free pages back to macOS. After a big, short-lived job (a disk scan,
    /// training) malloc otherwise keeps them, so the footprint stays at the job's peak.
    /// Returns the bytes released.
    ///
    /// Does nothing on Apple silicon: malloc there has no such step (libmalloc's xzone allocator).
    /// It lists freed pages for macOS to take whenever it needs them, though they still count here.
    @discardableResult
    public static func returnFreePages() -> Int { malloc_zone_pressure_relief(nil, 0) }
}
