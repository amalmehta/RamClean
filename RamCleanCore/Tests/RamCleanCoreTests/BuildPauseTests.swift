import XCTest
@testable import RamCleanCore

/// Pausing the builds over the limit and starting them again, with made-up signals.
final class BuildPauseTests: XCTestCase {
    /// Records the signals sent and pretends the listed pids are running, started at pid × 10.
    final class Fake: @unchecked Sendable {
        var sent: [String] = []
        var running: Set<Int32>
        var refuse: Set<Int32> = []
        init(running: Set<Int32>) { self.running = running }
        var pauser: BuildPauser {
            BuildPauser(send: { pid, sig in
                guard self.running.contains(pid), !self.refuse.contains(pid) else { return false }
                self.sent.append("\(sig == SIGSTOP ? "stop" : sig == SIGCONT ? "cont" : "?") \(pid)")
                return true
            }, started: { self.running.contains($0) ? Double($0) * 10 : nil })
        }
    }
    func job(_ pid: Int32, started: Double? = nil, pids: [Int32]? = nil, dir: String? = nil) -> BuildJob {
        BuildJob(pid: pid, tool: "xcodebuild", cpuPercent: 100, pids: pids, directory: dir, startedAt: started ?? Double(pid) * 10)
    }
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testTheOldestBuildsKeepGoing() {
        let jobs = [job(40, started: 400), job(10, started: 100), job(30, started: 300), job(20, started: 200)]
        XCTAssertEqual(BuildPause.extras(jobs, limit: 2).map(\.pid), [30, 40])
        XCTAssertEqual(BuildPause.extras(jobs, limit: 4), [])
        XCTAssertEqual(BuildPause.extras(jobs, limit: 9), [])
        // A limit of 0 never pauses everything: one build always keeps going.
        XCTAssertEqual(BuildPause.extras(jobs, limit: 0).map(\.pid), [20, 30, 40])
        // A build whose start time couldn't be read counts as the newest.
        var unknown = job(5); unknown.startedAt = nil
        XCTAssertEqual(BuildPause.extras(jobs + [unknown], limit: 4).map(\.pid), [5])
    }

    func testPauseStopsTheDriverFirstThenItsChildren() {
        let fake = Fake(running: [11, 12, 13])
        let paused = fake.pauser.pause(job(11, pids: [11, 12, 13, 14], dir: "/c/SparkForge/.claude/worktrees/x"), now: t0)
        // 14 exited since the sample: it can't be stopped, and that's fine.
        XCTAssertEqual(fake.sent, ["stop 11", "stop 12", "stop 13"])
        XCTAssertEqual(paused, PausedBuild(pid: 11, startedAt: 110, tool: "xcodebuild", label: "SparkForge", pids: [11, 12, 13, 14], pausedAt: t0))
    }

    func testPauseLeavesAloneABuildThatHasGoneOrWhosePidWasReused() {
        let fake = Fake(running: [12, 21])
        XCTAssertNil(fake.pauser.pause(job(11, pids: [11, 12]), now: t0))            // driver gone
        XCTAssertNil(fake.pauser.pause(job(21, started: 5, pids: [21]), now: t0))    // same pid, another process
        XCTAssertNil(fake.pauser.pause(job(1, pids: [1]), now: t0))                  // never launchd
        fake.running.insert(31); fake.refuse = [31]
        XCTAssertNil(fake.pauser.pause(job(31, pids: [31, 12]), now: t0))            // couldn't stop the driver: stop nothing
        XCTAssertEqual(fake.sent, [])
    }

    func testResumeContinuesChildrenBeforeTheDriverEvenWhenItHasGone() {
        let fake = Fake(running: [12, 13])
        let build = PausedBuild(pid: 11, startedAt: 110, tool: "cargo", label: "demo", pids: [11, 12, 13, 1], pausedAt: t0)
        XCTAssertFalse(fake.pauser.isAlive(build))
        fake.pauser.resume(build)
        XCTAssertEqual(fake.sent, ["cont 13", "cont 12"])
    }

    func testIsAliveNeedsTheSameProcess() {
        let fake = Fake(running: [11])
        XCTAssertTrue(fake.pauser.isAlive(PausedBuild(pid: 11, startedAt: 110, tool: "", label: "", pids: [11], pausedAt: t0)))
        XCTAssertTrue(fake.pauser.isAlive(PausedBuild(pid: 11, startedAt: nil, tool: "", label: "", pids: [11], pausedAt: t0)))
        XCTAssertFalse(fake.pauser.isAlive(PausedBuild(pid: 11, startedAt: 999, tool: "", label: "", pids: [11], pausedAt: t0)))
    }

    func testBuildsResumeOneAtATimeAsRoomOpens() {
        func paused(_ pid: Int32) -> PausedBuild { PausedBuild(pid: pid, startedAt: Double(pid) * 10, tool: "", label: "", pids: [pid], pausedAt: t0) }
        let list = [paused(30), paused(20), paused(40)]
        let alive: (PausedBuild) -> Bool = { $0.pid != 40 }
        // At the limit: only the build that ended is cleaned up.
        XCTAssertEqual(BuildPause.toResume(list, working: 3, limit: 3, isAlive: alive).map(\.pid), [40])
        // Room for one: the ended one, plus the live build that started first.
        XCTAssertEqual(BuildPause.toResume(list, working: 2, limit: 3, isAlive: alive).map(\.pid), [40, 20])
        // Plenty of room still resumes one per check.
        XCTAssertEqual(BuildPause.toResume(list, working: 0, limit: 3, isAlive: { _ in true }).map(\.pid), [20])
        XCTAssertEqual(BuildPause.toResume([], working: 0, limit: 3, isAlive: { _ in true }), [])
        // A limit of 0 from a bad saved setting still lets one run.
        XCTAssertEqual(BuildPause.toResume(list, working: 0, limit: 0, isAlive: { _ in true }).map(\.pid), [20])
        XCTAssertEqual(BuildPause.toResume(list, working: 1, limit: 0, isAlive: { _ in true }), [])
    }

    func testAnAppWithAPausedBuildCountsAsBusy() {
        func proc(_ pid: Int32, _ ppid: Int32, _ name: String) -> ProcessSnapshot {
            ProcessSnapshot(pid: pid, ppid: ppid, name: name, path: pid >= 100 && ppid == 1 ? "/Applications/\(name).app/Contents/MacOS/\(name)" : "/usr/bin/\(name)", footprintBytes: 50 << 20)
        }
        let processes = [proc(100, 1, "Terminal"), proc(101, 100, "zsh"), proc(102, 101, "xcodebuild"),
                         proc(200, 1, "Notes"), proc(300, 1, "Music")]
        let apps = [(100, "Terminal"), (200, "Notes"), (300, "Music")].map {
            RunningAppInfo(pid: Int32($0.0), bundleID: "com.example.\($0.1)", name: $0.1, bundlePath: "/Applications/\($0.1).app", isRegular: true)
        }
        let groups = AppGrouper.group(processes, apps: apps)
        let music = groups.first { $0.name == "Music" }!.id
        var busy: [String: ActiveWorkReason] = [music: .playingAudio]
        BuildPause.markBusy(&busy, groups: groups, tree: ProcessTree(processes), paused: [102])
        let named = Dictionary(uniqueKeysWithValues: groups.compactMap { g in busy[g.id].map { (g.name, $0) } })
        XCTAssertEqual(named, ["Terminal": .buildPaused, "Music": .playingAudio])
        XCTAssertEqual(ActiveWorkReason.buildPaused.text, "Build paused by RamClean")
        // With nothing paused, nothing changes.
        var untouched: [String: ActiveWorkReason] = [:]
        BuildPause.markBusy(&untouched, groups: groups, tree: ProcessTree(processes), paused: [])
        XCTAssertEqual(untouched, [:])
    }

    func testNoticeNamesWhatWasPaused() {
        func paused(_ pid: Int32, _ label: String) -> PausedBuild { PausedBuild(pid: pid, startedAt: nil, tool: "xcodebuild", label: label, pids: [pid], pausedAt: t0) }
        let one = BuildPause.pausedNotice([paused(1, "RamClean")])
        XCTAssertEqual(one.title, "Paused 1 build")
        XCTAssertEqual(one.body, "RamClean. RamClean starts it again, one at a time, as the other builds finish. Anything waiting on a paused build waits too.")
        let three = BuildPause.pausedNotice([paused(1, "SparkForge"), paused(2, "Ridge Run"), paused(3, "SparkForge")])
        XCTAssertEqual(three.title, "Paused 3 builds")
        XCTAssertTrue(three.body.hasPrefix("SparkForge ×2, Ridge Run. RamClean starts them again"))
        XCTAssertEqual(BuildPause.buttonLabel(1), "Pause 1 build")
        XCTAssertEqual(BuildPause.buttonLabel(4), "Pause 4 builds")
    }

    func testSavedListSurvivesARestartAndAnEmptyOneRemovesTheFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("paused-builds-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(BuildPause.load(from: url), [])
        let list = [PausedBuild(pid: 11, startedAt: 110.5, tool: "cargo", label: "demo", pids: [11, 12], pausedAt: t0)]
        BuildPause.save(list, to: url)
        XCTAssertEqual(BuildPause.load(from: url), list)
        BuildPause.save([], to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try Data("not json".utf8).write(to: url)
        XCTAssertEqual(BuildPause.load(from: url), [])
    }

    /// The real thing, on a process this test starts: stopped, seen as stopped, continued, ended.
    func testPausingAndResumingARealProcess() throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sleep")
        task.arguments = ["30"]
        try task.run()
        defer { task.terminate() }
        let pid = task.processIdentifier
        func isStopped() -> Bool {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
            return info.pbi_status == UInt32(SSTOP)
        }
        let pauser = BuildPauser()
        let job = BuildLoad.withDetails([BuildJob(pid: pid, tool: "sleep", cpuPercent: 50)])[0]
        XCTAssertNotNil(job.startedAt)
        let paused = try XCTUnwrap(pauser.pause(job, now: Date()))
        XCTAssertTrue(isStopped())
        XCTAssertTrue(pauser.isAlive(paused))
        pauser.resume(paused)
        XCTAssertFalse(isStopped())
        XCTAssertTrue(task.isRunning)
    }
}
