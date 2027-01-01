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

    func testASlowAnswerNeverHoldsUpTheCaller() {
        let release = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        let asked = Counter()
        let slow = BackgroundRead<Int64>(queue: DispatchQueue(label: "test.slow")) {
            asked.add(); started.signal(); release.wait(); return 42
        }
        let begin = Date()
        XCTAssertNil(slow.take())
        XCTAssertNil(slow.take())
        XCTAssertLessThan(Date().timeIntervalSince(begin), 0.5, "returned without waiting for the answer")
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        XCTAssertNil(slow.take(), "still being asked")
        XCTAssertEqual(asked.value, 1, "never asked twice at the same time")
        release.signal()
        var got: Int64?
        for _ in 0..<500 where got == nil { got = slow.take(); if got == nil { usleep(10_000) } }
        XCTAssertEqual(got, 42)
        // Handed over once; the next ask starts a fresh question.
        XCTAssertNil(slow.take())
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(asked.value, 2)
        release.signal()
    }

    func testAFailedAnswerIsAskedAgainNextTime() {
        let asked = Counter(), done = DispatchSemaphore(value: 0)
        let failing = BackgroundRead<Int64>(queue: DispatchQueue(label: "test.fail")) { asked.add(); done.signal(); return nil }
        XCTAssertNil(failing.take())
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        usleep(20_000)
        XCTAssertNil(failing.take())
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(asked.value, 2)
    }

    func testTrackerUsesPlainSpaceUntilTheSlowFigureArrives() {
        var t = DiskFreeTracker()
        XCTAssertEqual(t.free(plain: 5_000, now: 0, important: { nil }), 5_000)
        XCTAssertEqual(t.free(plain: 4_900, now: 15, important: { nil }), 4_900)
        XCTAssertEqual(t.free(plain: 4_800, now: 30, important: { 7_000 }), 7_000)
        XCTAssertEqual(t.free(plain: 4_700, now: 45, important: { nil }), 6_900)
    }

    func testSamplingReturnsPromptly() {
        let sampler = SystemSampler()
        let begin = Date()
        let first = sampler.sample()
        _ = sampler.sample()
        XCTAssertLessThan(Date().timeIntervalSince(begin), 2)
        XCTAssertGreaterThan(first.diskFree, 0)
    }
}

/// A count that can be raised from another queue.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
