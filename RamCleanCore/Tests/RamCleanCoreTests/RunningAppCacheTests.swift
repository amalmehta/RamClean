import XCTest
@testable import RamCleanCore

final class RunningAppCacheTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func app(_ pid: Int32, _ name: String = "App", path: String? = "/Applications/App.app", regular: Bool = true) -> RunningAppInfo {
        RunningAppInfo(pid: pid, bundleID: "com.example.\(pid)", name: name, bundlePath: path, isRegular: regular)
    }

    func testStartsNeedingARead() {
        XCTAssertTrue(RunningAppCache().needsRefresh(now: t0))
    }

    func testKeepsTheListUntilAMinuteHasPassed() {
        var cache = RunningAppCache()
        cache.replace([app(1), app(2)], now: t0)
        XCTAssertFalse(cache.needsRefresh(now: t0.addingTimeInterval(59)))
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(60)))
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(-1)), "the clock went back")
        XCTAssertEqual(cache.apps.map(\.pid), [1, 2])
    }

    func testAppsThatOpenAndCloseAreFollowedWithoutARead() {
        var cache = RunningAppCache()
        cache.replace([app(1), app(2)], now: t0)
        cache.add(app(3))
        cache.remove(pid: 1)
        XCTAssertEqual(cache.apps.map(\.pid), [2, 3])
        XCTAssertFalse(cache.needsRefresh(now: t0.addingTimeInterval(15)))
    }

    func testAnAppAnnouncedTwiceIsListedOnce() {
        var cache = RunningAppCache()
        cache.replace([app(1)], now: t0)
        cache.add(app(1, "Renamed", regular: false))
        XCTAssertEqual(cache.apps, [app(1, "Renamed", regular: false)])
    }

    func testAnAppStillStartingMeansReadingAgain() {
        var cache = RunningAppCache()
        cache.replace([app(1)], now: t0)
        cache.add(app(2, ""))
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(1)))
        cache.replace([app(1), app(2, "Two", path: nil)], now: t0.addingTimeInterval(1))
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(2)), "still no bundle")
        cache.replace([app(1), app(2, "Two")], now: t0.addingTimeInterval(2))
        XCTAssertFalse(cache.needsRefresh(now: t0.addingTimeInterval(3)))
    }

    func testAClosedAppThatCannotBeMatchedMeansReadingAgain() {
        var cache = RunningAppCache()
        cache.replace([app(1)], now: t0)
        cache.remove(pid: -1)
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(1)))
        cache.replace([app(1)], now: t0.addingTimeInterval(1))
        cache.remove(pid: 9)
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(2)))
    }

    func testInvalidateMeansReadingAgain() {
        var cache = RunningAppCache()
        cache.replace([app(1)], now: t0)
        cache.invalidate()
        XCTAssertTrue(cache.needsRefresh(now: t0.addingTimeInterval(1)))
    }
}
