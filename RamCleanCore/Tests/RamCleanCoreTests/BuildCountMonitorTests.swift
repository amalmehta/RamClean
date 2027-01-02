import XCTest
@testable import RamCleanCore

final class BuildCountMonitorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func monitor(limit: Double = 3) -> BuildCountMonitor {
        var p = Preferences()
        p.maxBuildsAtOnce = limit
        return BuildCountMonitor(prefs: p)
    }

    func testAlertsAfterAMinuteOverTheLimitWhateverTheCPU() {
        var m = monitor()
        XCTAssertFalse(m.update(builds: 4, now: t0))
        XCTAssertFalse(m.update(builds: 4, now: t0 + 59))
        XCTAssertTrue(m.update(builds: 4, now: t0 + 60))
    }

    func testAtTheLimitNeverAlerts() {
        var m = monitor()
        for i in 0..<20 { XCTAssertFalse(m.update(builds: 3, now: t0 + Double(i) * 30)) }
    }

    func testABuildThatComesAndGoesRestartsTheWait() {
        var m = monitor()
        XCTAssertFalse(m.update(builds: 4, now: t0))
        XCTAssertFalse(m.update(builds: 3, now: t0 + 40))
        XCTAssertFalse(m.update(builds: 4, now: t0 + 70))
        XCTAssertFalse(m.update(builds: 4, now: t0 + 120))
        XCTAssertTrue(m.update(builds: 4, now: t0 + 130))
    }

    func testWhileStillOverItRepeatsOnlyAfterTheRepeatTime() {
        var m = monitor()
        _ = m.update(builds: 5, now: t0)
        XCTAssertTrue(m.update(builds: 5, now: t0 + 60))
        XCTAssertFalse(m.update(builds: 5, now: t0 + 1800))
        XCTAssertTrue(m.update(builds: 5, now: t0 + 60 + 3600))
    }

    func testANewCrossingAlertsAgainButNotWithinTenMinutes() {
        var m = monitor()
        _ = m.update(builds: 5, now: t0)
        XCTAssertTrue(m.update(builds: 5, now: t0 + 60))
        XCTAssertFalse(m.update(builds: 2, now: t0 + 120))
        XCTAssertFalse(m.update(builds: 5, now: t0 + 180))
        XCTAssertFalse(m.update(builds: 5, now: t0 + 300))      // over for 2 min, but too soon
        XCTAssertTrue(m.update(builds: 5, now: t0 + 60 + 600))
    }

    func testAnAlertSentForTheCPULineIsNotSentAgain() {
        var m = monitor()
        _ = m.update(builds: 5, now: t0)
        m.noteAlert(now: t0 + 30)
        XCTAssertTrue(m.tooSoon(now: t0 + 60))
        XCTAssertFalse(m.update(builds: 5, now: t0 + 60))
    }

    func testSnoozedOrSwitchedOffStaysQuiet() {
        var m = monitor()
        m.snooze(until: t0 + 3600)
        _ = m.update(builds: 5, now: t0)
        XCTAssertFalse(m.update(builds: 5, now: t0 + 120))
        XCTAssertTrue(m.update(builds: 5, now: t0 + 3600))

        var off = monitor()
        off.prefs.alertsEnabled = false
        _ = off.update(builds: 9, now: t0)
        XCTAssertFalse(off.update(builds: 9, now: t0 + 600))
    }
}
