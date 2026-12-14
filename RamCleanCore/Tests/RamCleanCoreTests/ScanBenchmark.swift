import XCTest
@testable import RamCleanCore

/// Times a real disk scan of your home folder: a first scan, a refresh that reuses remembered
/// sizes and the last home walk, and a scan after an app relaunch (both reloaded from disk).
/// Opt-in: RAMCLEAN_BENCH=1 swift test --filter ScanBenchmark
final class ScanBenchmark: XCTestCase {
    func testTimeRealScan() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAMCLEAN_BENCH"] == "1")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ramclean-bench-sizes.json")
        try? FileManager.default.removeItem(at: file)
        let walkFile = FileManager.default.temporaryDirectory.appendingPathComponent("ramclean-bench-memory.json")
        try? FileManager.default.removeItem(at: walkFile)
        var cache = SizeCache(), walk = ScanMemory()
        for label in ["first scan", "refresh", "after relaunch"] {
            if label == "after relaunch" {
                cache.save(to: file); cache = SizeCache(contentsOf: file)
                walk.save(to: walkFile); walk = ScanMemory(contentsOf: walkFile)
            }
            var scanner = DiskScanner()
            scanner.sizeCache = cache
            scanner.scanMemory = walk
            let t0 = Date()
            var firstCache: Double?, lastCache = 0.0
            let report = scanner.scan(progress: { _, found in
                let caches = found.filter { $0.kind == .cache }.count
                if caches > 0 { firstCache = firstCache ?? Date().timeIntervalSince(t0); lastCache = Date().timeIntervalSince(t0) }
            })
            print(String(format: "BENCH %@: %.1fs total; caches shown from %.1fs to %.1fs; %d items",
                         label, Date().timeIntervalSince(t0), firstCache ?? -1, lastCache, report.items.count))
        }
    }

    /// How much memory a real scan leaves behind once its results are dropped, and how much of
    /// that macOS gets back when malloc is asked to return free pages.
    /// Opt-in: RAMCLEAN_BENCH=1 swift test --filter ScanBenchmark/testScanMemoryResidue
    func testScanMemoryResidue() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAMCLEAN_BENCH"] == "1")
        func mb() -> Double { Double(MemoryFootprint.current() ?? 0) / 1_048_576 }
        let before = mb()
        var peak = 0.0
        for round in 1...3 {
            autoreleasepool {
                var scanner = DiskScanner()
                scanner.sizeCache = SizeCache(); scanner.scanMemory = ScanMemory()
                let report = scanner.scan(progress: { _, _ in })
                peak = max(peak, mb())
                print(String(format: "BENCH scan %d: %d items, footprint %.0f MB", round, report.items.count, mb()))
            }
            print(String(format: "BENCH after scan %d dropped: %.0f MB", round, mb()))
        }
        let kept = mb()
        MemoryFootprint.returnFreePages()
        print(String(format: "BENCH before %.0f MB, peak %.0f MB, after scans %.0f MB, after returning free pages %.0f MB",
                     before, peak, kept, mb()))
    }
}
