import XCTest
@testable import RamCleanCore

final class CheckGuardTests: XCTestCase {
    func testOneCheckAtATime() {
        var g = CheckGuard()
        XCTAssertEqual(g.start(uptime: 100), .go(1))
        XCTAssertEqual(g.start(uptime: 115), .wait)
        XCTAssertTrue(g.finish(1))
        XCTAssertEqual(g.start(uptime: 130), .go(2))
    }

    func testAStuckCheckIsGivenUpOnAndItsLateAnswerDropped() {
        var g = CheckGuard()
        XCTAssertEqual(g.start(uptime: 0), .go(1))
        XCTAssertEqual(g.start(uptime: CheckGuard.firstWait - 1), .wait)
        XCTAssertEqual(g.start(uptime: CheckGuard.firstWait), .replace(2))
        XCTAssertEqual(g.givenUp, 1)
        XCTAssertFalse(g.finish(1), "the stuck check's answer is old")
        XCTAssertEqual(g.start(uptime: CheckGuard.firstWait + 15), .wait, "the new check is still the running one")
        XCTAssertTrue(g.finish(2))
        XCTAssertEqual(g.start(uptime: CheckGuard.firstWait + 30), .go(3))
    }

    func testTheWaitDoublesWhileChecksKeepSticking() {
        var g = CheckGuard()
        var t: TimeInterval = 0, waits: [TimeInterval] = []
        _ = g.start(uptime: t)
        for _ in 0..<8 {
            waits.append(g.wait)
            XCTAssertEqual(g.start(uptime: t + g.wait - 1), .wait)
            t += g.wait
            guard case .replace = g.start(uptime: t) else { return XCTFail("not given up on") }
        }
        XCTAssertEqual(waits, [120, 240, 480, 960, 1920, 3600, 3600, 3600])
        XCTAssertEqual(g.givenUp, 8)
    }

    func testAFinishedCheckPutsTheWaitBack() {
        var g = CheckGuard()
        _ = g.start(uptime: 0)
        guard case .replace(let id) = g.start(uptime: 500) else { return XCTFail() }
        XCTAssertEqual(g.wait, 240)
        XCTAssertTrue(g.finish(id))
        XCTAssertEqual(g.wait, CheckGuard.firstWait)
        XCTAssertEqual(g.givenUp, 0)
    }

    func testAnAnswerNobodyAskedForChangesNothing() {
        var g = CheckGuard()
        XCTAssertFalse(g.finish(7))
        XCTAssertEqual(g.start(uptime: 0), .go(1))
        XCTAssertFalse(g.finish(7))
        XCTAssertEqual(g.start(uptime: 1), .wait)
    }

    func testAClockThatSeemsToGoBackStartsTheWaitAgain() {
        var g = CheckGuard()
        _ = g.start(uptime: 1000)
        XCTAssertEqual(g.start(uptime: 10), .wait)
        XCTAssertEqual(g.start(uptime: 10 + CheckGuard.firstWait - 1), .wait)
        XCTAssertEqual(g.start(uptime: 10 + CheckGuard.firstWait), .replace(2))
    }
}
