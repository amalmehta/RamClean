import XCTest
@testable import RamCleanCore

/// `DiskFreeTracker`: the costly free-space figure only every few minutes, plain free space in between.
final class DiskFreeTests: XCTestCase {
    func testDiskFreeReadsTheCostlyFigureOnlyWhenDue() {
        var t = DiskFreeTracker(refreshInterval: 300)
        var reads = 0
        func important() -> Int64? { reads += 1; return 13_000 }
        XCTAssertEqual(t.free(plain: 11_000, now: 0, important: important), 13_000)
        // 1,000 bytes written since: shows at once, without asking again.
        XCTAssertEqual(t.free(plain: 10_000, now: 15, important: important), 12_000)
        XCTAssertEqual(t.free(plain: 12_500, now: 30, important: important), 14_500)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(t.free(plain: 12_500, now: 300, important: important), 13_000, "re-anchored after 5 minutes")
        XCTAssertEqual(reads, 2)
    }

    func testDiskFreeFallsBackToPlainWhenTheCostlyFigureFails() {
        var t = DiskFreeTracker()
        XCTAssertEqual(t.free(plain: 500, now: 0, important: { nil }), 500)
        XCTAssertEqual(t.free(plain: 400, now: 1, important: { 1_000 }), 1_000)
        XCTAssertEqual(t.free(plain: 9_000_000, now: 2, important: { nil }), 9_000_600)
        XCTAssertEqual(t.free(plain: 0, now: 3, important: { nil }), 600)
        var low = DiskFreeTracker()
        _ = low.free(plain: 1_000, now: 0, important: { 100 })
        XCTAssertEqual(low.free(plain: 0, now: 1, important: { nil }), 0, "never below zero")
    }
}
