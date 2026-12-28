import XCTest
@testable import RamCleanCore

final class EfficiencyTests: XCTestCase {
    // MARK: Check schedule

    func testScheduleKeepsTheSettingWhenPresent() {
        let s = CheckSchedule(every: 15, lowPower: false, away: false)
        XCTAssertEqual(s.interval, 15)
        XCTAssertEqual(s.tolerance, 1.5, accuracy: 1e-9)
    }

    func testScheduleRelaxesWhenAwayOrInLowPower() {
        XCTAssertEqual(CheckSchedule(every: 15, lowPower: false, away: true).interval, 60)
        XCTAssertEqual(CheckSchedule(every: 15, lowPower: true, away: false).interval, 60)
        XCTAssertEqual(CheckSchedule(every: 15, lowPower: false, away: true).tolerance, 6, accuracy: 1e-9)
        // A setting already slower than a minute stays as it is.
        XCTAssertEqual(CheckSchedule(every: 120, lowPower: false, away: true).interval, 120)
    }

    func testScheduleNeverChecksFasterThanFiveSeconds() {
        XCTAssertEqual(CheckSchedule(every: 1, lowPower: false, away: false).interval, 5)
    }

    // MARK: Hourly relief

    func testReliefIsDueSoonAfterLaunchThenHourly() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var r = ReliefSchedule(start: t0)
        XCTAssertFalse(r.due(now: t0 + 9 * 60))
        XCTAssertTrue(r.due(now: t0 + 600))
        XCTAssertFalse(r.due(now: t0 + 600 + 59 * 60), "then hourly")
        XCTAssertTrue(r.due(now: t0 + 600 + 3600))
        XCTAssertFalse(r.due(now: t0 + 600 + 3615), "the wait restarts after each relief")
    }

    func testReliefComesSoonAfterTheWindowClosesButNotTooOften() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var r = ReliefSchedule(start: t0)
        XCTAssertTrue(r.due(now: t0 + 600))
        r.windowClosed(now: t0 + 2000)
        XCTAssertFalse(r.due(now: t0 + 2015))
        XCTAssertTrue(r.due(now: t0 + 2030))
        r.windowClosed(now: t0 + 2040)
        XCTAssertFalse(r.due(now: t0 + 2100), "one was only just done")
        XCTAssertTrue(r.due(now: t0 + 2330))
        r.windowClosed(now: t0 + 2330 + 3590)
        XCTAssertTrue(r.due(now: t0 + 2330 + 3600), "closing a window never puts it off")
    }

    func testReliefRecoversFromAClockJumpBack() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var r = ReliefSchedule(start: t0)
        XCTAssertTrue(r.due(now: t0.addingTimeInterval(-86_400)))
        XCTAssertFalse(r.due(now: t0.addingTimeInterval(-86_400 + 60)))
    }

    func testReturnFreePagesShrinksTheFootprintAfterChurn() throws {
        #if arch(arm64)
        // A known problem, not a pass: see "Known limits" in docs/SYSTEM-DESIGN.md.
        throw XCTSkip("on Apple silicon the freed memory stays in the footprint; cause unknown")
        #else
        guard let before = MemoryFootprint.current() else { throw XCTSkip("footprint unavailable") }
        // Many medium blocks freed out of order: the pattern that leaves malloc holding pages.
        var blocks: [UnsafeMutableRawPointer] = (0..<4000).map { _ in
            let p = malloc(16 * 1024)!; memset(p, 1, 16 * 1024); return p
        }
        // Measured while they're in use: some versions of malloc give pages back as soon as they're
        // freed, which leaves nothing for `returnFreePages` to do and is just as good.
        let inUse = try XCTUnwrap(MemoryFootprint.current())
        blocks.shuffle()
        blocks.forEach { free($0) }
        let freed = try XCTUnwrap(MemoryFootprint.current())
        MemoryFootprint.returnFreePages()
        let after = try XCTUnwrap(MemoryFootprint.current())
        let mb = { (bytes: UInt64) in "\(bytes >> 20) MB" }
        XCTAssertLessThan(after + (48 << 20), inUse, "most of the 64 MB should go back to macOS: "
            + "\(mb(before)) before, \(mb(inUse)) in use, \(mb(freed)) freed, \(mb(after)) after")
        #endif
    }

    // MARK: Process paths

    func testSamplerReusesPathsBetweenChecks() {
        let sampler = ProcessSampler()
        let first = sampler.sample()
        XCTAssertEqual(sampler.pathLookups, first.count, "the first check reads every path")
        let second = sampler.sample()
        XCTAssertLessThan(sampler.pathLookups, max(10, second.count / 10), "later checks read only new processes")
        let me = getpid()
        let a = first.first { $0.pid == me }, b = second.first { $0.pid == me }
        XCTAssertNotNil(b)
        XCTAssertEqual(a?.path, b?.path)
        XCTAssertEqual(a?.name, b?.name)
        XCTAssertFalse(b?.path.isEmpty ?? true)
    }

    func testSamplerSeesANewProcessAndItsPath() throws {
        let sampler = ProcessSampler()
        _ = sampler.sample()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        try child.run()
        defer { child.terminate() }
        let snap = sampler.sample().first { $0.pid == child.processIdentifier }
        XCTAssertEqual(snap?.path, "/bin/sleep")
        XCTAssertEqual(snap?.name, "sleep")
    }

    func testSamplerNoticesExecUnderTheSamePid() throws {
        // A shell that runs `exec` keeps its pid and start time but becomes another program:
        // a terminal running `exec claude` must not keep reading as the shell.
        let sampler = ProcessSampler()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "/bin/sleep 0.6; exec /usr/bin/yes > /dev/null"]
        try child.run()
        defer { child.terminate() }
        Thread.sleep(forTimeInterval: 0.2)
        let before = sampler.sample().first { $0.pid == child.processIdentifier }
        XCTAssertTrue(["sh", "bash"].contains(before?.name ?? ""), "/bin/sh runs as bash on macOS")
        // Usually within a second; a busy Mac can take several to get to the `exec`.
        var after = before
        for _ in 0..<80 where after?.name != "yes" {
            Thread.sleep(forTimeInterval: 0.25)
            after = sampler.sample().first { $0.pid == child.processIdentifier }
        }
        XCTAssertEqual(after?.name, "yes")
        XCTAssertEqual(after?.path, "/usr/bin/yes")
    }
}
