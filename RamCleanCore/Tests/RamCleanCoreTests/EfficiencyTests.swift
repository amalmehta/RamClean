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
        let steps = "\(mb(before)) before, \(mb(inUse)) in use, \(mb(freed)) freed, \(mb(after)) after"
        if after + (48 << 20) < inUse { return }
        // Apple silicon's malloc keeps freed pages on a list macOS can take from at any time. They
        // still count in the footprint, so ask macOS whether it really could have them back.
        let reclaimable = try XCTUnwrap(Self.reclaimableBytes(), "footprint didn't say; \(steps)")
        XCTAssertGreaterThan(reclaimable, 48 << 20, "the 64 MB is neither returned nor reclaimable: \(steps), \(mb(reclaimable)) reclaimable")
    }

    /// The "Reclaimable" total that `/usr/bin/footprint` reports for this process.
    private static func reclaimableBytes() throws -> UInt64? {
        let tool = Process(), out = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/footprint")
        tool.arguments = ["\(getpid())"]
        tool.standardOutput = out
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        tool.waitUntilExit()
        // "  48 MB      12 MB       400 KB       6499    TOTAL"
        guard let total = text.split(separator: "\n").last(where: { $0.hasSuffix("TOTAL") }) else { return nil }
        let f = total.split(separator: " ")
        guard f.count == 8, let n = Double(f[4]), let unit = ["B": 1.0, "KB": 1024, "MB": 1_048_576, "GB": 1_073_741_824][String(f[5])] else { return nil }
        return UInt64(n * unit)
    }

    func testReclaimableIsReadFromTheFootprintTool() throws {
        XCTAssertNotNil(try Self.reclaimableBytes(), "the output changed, or it couldn't look at this process")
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
