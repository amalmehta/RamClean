import XCTest
@testable import RamCleanCore

final class StuckTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private let all: Set<String> = ["Mail", "Chrome"]

    func testOffByDefaultAndSurvivesOldSettings() throws {
        XCTAssertFalse(Preferences().noticeStuckApps)
        XCTAssertFalse(try JSONDecoder().decode(Preferences.self, from: Data(#"{"checkInterval":30}"#.utf8)).noticeStuckApps)
        var on = Preferences(); on.noticeStuckApps = true
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(on)).noticeStuckApps)
    }

    func testToldOnlyAfterThreeMinutesOfNeverAnswering() {
        var watch = StuckWatch()
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(0)), .init())
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(120)), .init())
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(180)).stuck, ["Mail"])
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(240)), .init(), "told once")
    }

    func testOneAnswerStartsTheWaitOver() {
        var watch = StuckWatch()
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(0))
        _ = watch.update(unresponsive: [], running: all, now: at(120))
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(180)), .init())
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(300)), .init())
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(360)).stuck, ["Mail"])
    }

    func testRecoveringOrQuittingTakesTheNoticeBackAndItIsntRepeatedForSixHours() {
        var watch = StuckWatch()
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(0))
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(180))
        XCTAssertEqual(watch.update(unresponsive: [], running: all, now: at(240)).recovered, ["Mail"])
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(300))
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(600)), .init(), "told under six hours ago")
        let later = StuckWatch.repeatGap + 600
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(later)).stuck, ["Mail"])
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: ["Chrome"], now: at(later + 30)).recovered, ["Mail"], "it quit")
    }

    func testAnOverloadedMacCountsNothing() {
        var watch = StuckWatch()
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(0))
        XCTAssertEqual(watch.update(unresponsive: all, running: all, loadPerCore: EaseLedger.backOffLoad, now: at(200)), .init())
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(260)), .init(), "the wait started over")
        XCTAssertEqual(watch.update(unresponsive: ["Mail"], running: all, now: at(440)).stuck, ["Mail"])
    }

    func testRemoveForgetsAnAppAndTheNoticeSaysWhatItCosts() {
        var watch = StuckWatch()
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(0))
        _ = watch.update(unresponsive: ["Mail"], running: all, now: at(180))
        watch.remove("Mail")
        XCTAssertTrue(watch.open.isEmpty)
        XCTAssertEqual(watch.update(unresponsive: [], running: all, now: at(200)), .init())
        let notice = StuckWatch.notice("Mail")
        XCTAssertEqual(notice.title, "Mail has stopped responding")
        XCTAssertTrue(notice.body.contains("3 minutes") && notice.body.contains("loses unsaved work"))
    }
}
