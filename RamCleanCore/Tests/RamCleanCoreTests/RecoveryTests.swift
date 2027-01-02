import XCTest
@testable import RamCleanCore

/// Behaving on an overloaded Mac, and recovering when something goes wrong.
final class RecoveryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("Recovery-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        chmod(dir.path, 0o700)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Overload

    func testOverloadHasTwoLinesSoItDoesNotFlip() {
        var w = OverloadWatch()
        XCTAssertEqual([1.9, 2.0, 1.6, 1.4, 1.9].map { w.update(loadPerCore: $0) }, [false, true, true, false, false])
    }

    func testAPacerWaitsOutAnOverloadThenCarriesOn() {
        var clock = 0.0, loads = [0.5, 9, 9, 1.0]
        let p = OverloadPacer(load: { loads.isEmpty ? 0 : loads.removeFirst() }, now: { clock }, sleep: { clock += $0 })
        p.pace()
        XCTAssertEqual(p.waited, 0)
        p.pace() // asked a moment ago: not asked again
        XCTAssertEqual(loads.count, 3)
        clock += 6
        p.pace()
        XCTAssertEqual(p.waited, 10)
    }

    func testAPacerGivesUpWaitingOnAMacThatIsAlwaysOverloaded() {
        var clock = 0.0
        let p = OverloadPacer(load: { 50 }, now: { clock }, sleep: { clock += $0 })
        for _ in 0..<5 { p.pace(); clock += 10 }
        XCTAssertEqual(p.waited, OverloadPacer.longestWait)
    }

    func testMeasuringIsPutOffButNotForever() {
        XCTAssertTrue(MeasureStart.isAllowed(overloaded: false, dueSince: t0, now: t0))
        XCTAssertFalse(MeasureStart.isAllowed(overloaded: true, dueSince: t0, now: t0 + 3600))
        XCTAssertTrue(MeasureStart.isAllowed(overloaded: true, dueSince: t0, now: t0 + 3 * 3600))
    }

    func testMeasuringPacesEveryFolder() throws {
        for d in ["a/b", "c"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(d), withIntermediateDirectories: true) }
        let lock = NSLock()
        var known = PackageSizes(), n = 0
        _ = FolderSizes.measure([DiskScanner.realPath(dir.path)], free: 1, known: &known, pace: { lock.lock(); n += 1; lock.unlock() })
        XCTAssertEqual(n, 4)
    }

    func testChecksSlowDownDuringAnOverload() {
        func every(_ s: TimeInterval, away: Bool = false) -> TimeInterval { CheckSchedule(every: s, lowPower: false, away: away, overloaded: true).interval }
        XCTAssertEqual(every(15), 30)
        XCTAssertEqual(every(120), 120)
        XCTAssertEqual(every(15, away: true), 60)
    }

    // MARK: Just-opened apps

    private func app(_ cpu: Double, pid: Int32 = 1, kind: GroupKind = .app) -> AppGroup {
        AppGroup(id: "a", kind: kind, name: "A", bundleID: "a", bundlePath: nil, mainPID: pid, pids: [pid], memoryBytes: 2 << 20,
                 cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: 0)
    }

    func testAnAppThatJustOpenedIsNotACPUHogYet() {
        var h = CPUHistory()
        _ = h.record([app(300)], now: t0)
        XCTAssertEqual(h.unsettled, ["a"])
        _ = h.record([app(300)], now: t0 + 30)
        _ = h.record([app(300)], now: t0 + 60)
        XCTAssertEqual(h.unsettled, ["a"])
        _ = h.record([app(300)], now: t0 + 90)
        XCTAssertEqual(h.unsettled, [])
        // Opened again: starts over, and what it used before is forgotten.
        XCTAssertEqual(h.record([app(10, pid: 2)], now: t0 + 105)["a"], 10)
        XCTAssertEqual(h.unsettled, ["a"])
        _ = h.record([app(300, kind: .background)], now: t0)
        XCTAssertEqual(h.unsettled, [])
    }

    /// Once a minute, as while you're away, still settles.
    func testAppsSettleWithChecksAMinuteApart() {
        var h = CPUHistory()
        for i in 0..<3 { _ = h.record([app(50)], now: t0 + Double(i) * 60) }
        XCTAssertEqual(h.unsettled, [])
    }

    func testUnsettledAppsAreNeitherSuggestedNorEased() {
        var prefs = Preferences(); prefs.easeEnabled = true; prefs.autoCleanEnabled = false
        func judge(_ unsettled: Set<String>) -> Assessment {
            Assessor(prefs: prefs, frontmostKey: nil, selfBundleID: nil, audioPIDs: [], cpuAverages: ["a": 300], unsettled: unsettled, now: t0)
                .assess([app(300)], stats: { _ in
                    HabitStats(minutesSinceActive: 5000, foregroundMinutesToday: 0, avgDailyMinutes14d: 0, daysUsed14d: 0, launches7d: 0,
                               timesKept: 0, timesQuit: 0, regrets: 0)
                }, score: { _ in (0.99, false) })[0]
        }
        let roomy = SystemSnapshot(totalMemory: 100, usedMemory: 10)
        func suggested(_ a: Assessment) -> Bool {
            SuggestionPolicy(prefs: prefs).pick(from: [a], system: roomy, lastNotified: [:], lastAnyNotification: nil, now: t0) != nil
        }
        XCTAssertTrue(suggested(judge([])))
        XCTAssertFalse(suggested(judge(["a"])))
        XCTAssertTrue(EaseLedger.shouldEase(judge([]), prefs: prefs))
        XCTAssertFalse(EaseLedger.shouldEase(judge(["a"]), prefs: prefs))
    }

    // MARK: Disk space going fast

    private func history(_ points: [(hours: Double, gb: Double)]) -> DiskHistory {
        var h = DiskHistory()
        for p in points { h.record(free: Int64(p.gb * 1e9), at: t0 + p.hours * 3600) }
        return h
    }

    func testFastLossIsNoticedWithinHours() {
        // 2027-01-01, as it happened.
        let h = history([(0, 46.4), (0.5, 38.0), (1, 28.0), (1.5, 28.9), (2, 36.1), (2.5, 29.1), (3, 35.3), (3.5, 25.2)])
        let loss = h.fastLoss(free: 25_200_000_000, now: t0 + 3.5 * 3600)
        XCTAssertEqual(loss?.since, t0)
        XCTAssertEqual(loss?.lost, 21_200_000_000)
    }

    func testOrdinaryUseIsNotFastLoss() {
        XCTAssertNil(history([(0, 400)]).fastLoss(free: 380_000_000_000, now: t0 + 3600), "a small share of a roomy disk")
        XCTAssertNil(history([(0, 20)]).fastLoss(free: 12_000_000_000, now: t0 + 3600), "under 10 GB")
        XCTAssertNil(history([(0, 46)]).fastLoss(free: 25_000_000_000, now: t0 + 5 * 3600), "over four hours ago")
        XCTAssertNil(DiskHistory().fastLoss(free: 1, now: t0))
        XCTAssertNil(history([(0, 20)]).fastLoss(free: 50_000_000_000, now: t0 + 60), "gained")
    }

    func testFastLossAlertWaitsToNameWhatGrewThenHoldsOff() {
        let loss = DiskHistory.FastLoss(lost: 20_000_000_000, since: t0)
        var a = FastLossAlert()
        func due(_ minutes: Double, _ measured: Bool, last: Date? = nil, loss: DiskHistory.FastLoss? = loss, on: Bool = true) -> Bool {
            a.isDue(enabled: on, loss: loss, measured: measured, lastSent: last, now: t0 + minutes * 60)
        }
        XCTAssertFalse(due(0, true), "not on the first look")
        XCTAssertFalse(due(1.9, true))
        XCTAssertTrue(due(2, true))
        XCTAssertFalse(due(10, false))
        XCTAssertFalse(due(20, false))
        XCTAssertTrue(due(25, false), "sent without a name after 15 minutes")
        XCTAssertFalse(due(60, true, last: t0), "once in six hours")
        a = FastLossAlert()
        XCTAssertFalse(due(0, true))
        XCTAssertFalse(due(1, true, loss: nil)) // stopped
        XCTAssertFalse(due(3, true), "starts over")
        XCTAssertFalse(due(9, true, on: false))
    }

    func testFastLossAlertSaysHowMuchAndWhatGrew() {
        let s = SystemSnapshot(totalMemory: 1, usedMemory: 0, diskTotal: 1_000_000_000_000, diskFree: 25_000_000_000)
        let growth = DiskGrowth(since: t0, items: [.init(path: "/Users/me/code/webapp", bytes: 7_000_000_000)])
        let c = AlertRecommender.diskFastLoss(s, nil, growth: growth, loss: .init(lost: 21_000_000_000, since: t0), now: t0 + 3.6 * 3600)
        XCTAssertEqual(c.title, "Disk space is going fast")
        XCTAssertTrue(c.body.contains("went in the last 4 hours"), c.body)
        XCTAssertTrue(c.body.contains("code › webapp"), c.body)
        XCTAssertEqual(c.resource, .disk)
    }

    // MARK: Why it closed

    private func start(_ script: String) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", script]
        try p.run()
        return p
    }

    func testTheWatchLearnsHowAProcessEnded() throws {
        func ended(_ script: String, _ act: (pid_t) -> Void = { _ in }) throws -> String? {
            let p = try start(script), watch = ExitWatch(pid: p.processIdentifier)
            act(p.processIdentifier)
            guard case .exited(let status) = watch.wait(20) else { return nil }
            return CloseReport.describe(status: status)
        }
        XCTAssertEqual(try ended("sleep 0.3; exit 3"), "It closed by itself with error 3")
        XCTAssertEqual(try ended("sleep 0.3"), "It closed by itself")
        XCTAssertEqual(try ended("exec sleep 30") { kill($0, SIGKILL) }, "It was force quit, or macOS ended it")
        XCTAssertEqual(try ended("exec sleep 30") { kill($0, SIGSEGV) }, "It crashed (signal 11)")
        XCTAssertEqual(try ended("exec sleep 30") { kill($0, SIGTERM) }, "Something ended it (signal 15)")
    }

    func testTheWatchCanWaitAgainAndHandlesAProcessThatHasGone() throws {
        let p = try start("exec sleep 30"), watch = ExitWatch(pid: p.processIdentifier)
        XCTAssertEqual(watch.wait(0.1), .stillRunning)
        p.terminate()
        XCTAssertNotEqual(watch.wait(20), .stillRunning)
        p.waitUntilExit()
        XCTAssertEqual(ExitWatch(pid: p.processIdentifier).wait(5), .exited(nil))
    }

    func testReportsAndNotesAreTakenOnce() {
        XCTAssertNil(CloseReport.take(from: dir))
        let r = CloseReport(date: t0, reason: "It crashed (signal 11)")
        r.save(in: dir)
        XCTAssertEqual(CloseReport.take(from: dir), r)
        XCTAssertNil(CloseReport.take(from: dir))
        let n = QuitNote(directory: dir)
        n.write("Dock asked it to quit")
        XCTAssertEqual(n.take(), "Dock asked it to quit")
        XCTAssertNil(n.take())
    }

    // MARK: Freezes

    func testAFreezeNeedsTwoLooksAndALongSilence() {
        var f = FreezePolicy()
        func look(_ quiet: TimeInterval, pid: pid_t = 7, every: TimeInterval = 15, held: Bool = false, load: Double = 0.5) -> TimeInterval? {
            f.frozenFor(Heartbeat(pid: 7, at: 1000, every: every), pid: pid, held: held, loadPerCore: load, uptime: 1000 + quiet)
        }
        XCTAssertNil(look(599))
        XCTAssertEqual(f.nextLook, 300)
        XCTAssertNil(look(600))
        XCTAssertEqual(f.nextLook, 60, "looks again soon before acting")
        XCTAssertEqual(look(660), 660)
        f = FreezePolicy()
        XCTAssertNil(look(600)); XCTAssertNil(look(20)); XCTAssertNil(look(600), "it answered in between")
        f = FreezePolicy()
        for q in [700.0, 1100] { XCTAssertNil(look(q, load: 50), "twice as patient when overloaded") }
        XCTAssertNil(look(1200, load: 50)); XCTAssertEqual(look(1260, load: 50), 1260)
        f = FreezePolicy()
        for _ in 0..<3 {
            XCTAssertNil(look(5000, pid: 8), "another copy's")
            XCTAssertNil(look(5000, held: true), "paused, or in a debugger")
            XCTAssertNil(look(1100, every: 300), "checks set far apart")
            XCTAssertNil(look(-50), "the Mac restarted")
            XCTAssertNil(f.frozenFor(nil, pid: 7, held: false, loadPerCore: 0, uptime: 9999))
        }
    }

    func testHeartbeatRoundTripsAndIgnoresJunk() throws {
        XCTAssertNil(Heartbeat.load(from: dir))
        let b = Heartbeat(pid: 42, at: 1234.5, every: 30)
        b.save(in: dir)
        XCTAssertEqual(Heartbeat.load(from: dir), b)
        try Data("nonsense".utf8).write(to: dir.appendingPathComponent("heartbeat"))
        XCTAssertNil(Heartbeat.load(from: dir))
    }

    func testAStoppedProcessIsHeld() throws {
        let p = try start("exec sleep 30")
        defer { kill(p.processIdentifier, SIGKILL) }
        XCTAssertFalse(FreezePolicy.isHeld(p.processIdentifier))
        kill(p.processIdentifier, SIGSTOP)
        XCTAssertNotNil(Opening.wait(10, every: 0.05) { FreezePolicy.isHeld(p.processIdentifier) ? true : nil })
    }

    func testOpeningHasLimits() throws {
        XCTAssertTrue(try Opening.run("/usr/bin/true", [], limit: 30))
        XCTAssertFalse(try Opening.run("/bin/sleep", ["30"], limit: 0.3))
        XCTAssertThrowsError(try Opening.run("/no/such/tool", [], limit: 1))
        var asked = 0
        XCTAssertEqual(Opening.wait(30, every: 0.01) { asked += 1; return asked == 3 ? "here" : nil }, "here")
        XCTAssertNil(Opening.wait(0.05, every: 0.01) { nil as Int? })
    }

    // MARK: Paused builds

    private final class Box<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    func testBuildsAreRememberedBeforeTheyAreStopped() {
        let url = dir.appendingPathComponent("paused-builds.json")
        let saved = PausedBuild(pid: 5, startedAt: 50, tool: "cargo", label: "old", pids: [5], pausedAt: t0)
        let onDisk = Box<[[Int32]]>([])
        let pauser = BuildPauser(send: { pid, _ in onDisk.value.append(BuildPause.load(from: url).map(\.pid)); return pid != 20 },
                                 started: { Double($0) * 10 })
        let jobs = [10, 20].map { BuildJob(pid: $0, tool: "xcodebuild", cpuPercent: 100, pids: [$0], startedAt: Double($0) * 10) }
        XCTAssertEqual(BuildPause.pause(jobs, with: pauser, alreadyPaused: [saved], savedTo: url, now: t0)?.map(\.pid), [10])
        XCTAssertEqual(onDisk.value.first, [5, 10, 20], "saved before the first signal")
        XCTAssertEqual(BuildPause.load(from: url).map(\.pid), [5, 10], "20 couldn't be stopped")
    }

    func testNothingIsStoppedWhenTheListCannotBeSaved() {
        let sent = Box(0)
        let pauser = BuildPauser(send: { _, _ in sent.value += 1; return true }, started: { Double($0) * 10 })
        let job = BuildJob(pid: 10, tool: "xcodebuild", cpuPercent: 100, pids: [10], startedAt: 100)
        chmod(dir.path, 0o500) // as on a full disk
        XCTAssertNil(BuildPause.pause([job], with: pauser, alreadyPaused: [], savedTo: dir.appendingPathComponent("paused-builds.json"), now: t0))
        XCTAssertEqual(sent.value, 0)
        XCTAssertEqual(BuildPause.pause([], with: pauser, alreadyPaused: [], savedTo: dir.appendingPathComponent("paused-builds.json"), now: t0), [])
    }

    // MARK: Damaged files

    private func setAside(_ prefix: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(prefix + ".damaged-") }
    }

    func testDamagedFilesAreSetAside() throws {
        let junk = Data("{\"half\":".utf8)
        let files = ["kills", "disk-history", "folder-sizes", "background-apps", "undo", "paused-builds"]
        for f in files { try junk.write(to: dir.appendingPathComponent(f + ".json")) }
        XCTAssertTrue(KillLedger(directory: dir).pending.isEmpty)
        XCTAssertTrue(DiskHistory(contentsOf: dir.appendingPathComponent("disk-history.json")).samples.isEmpty)
        XCTAssertTrue(FolderSizeLog(contentsOf: dir.appendingPathComponent("folder-sizes.json")).entries.isEmpty)
        XCTAssertTrue(BackgroundAppLog(contentsOf: dir.appendingPathComponent("background-apps.json"), now: t0).lastRun.isEmpty)
        XCTAssertNil(AutoCleanUndo.load(from: dir.appendingPathComponent("undo.json"), now: t0))
        XCTAssertTrue(BuildPause.load(from: dir.appendingPathComponent("paused-builds.json")).isEmpty)
        for f in files {
            let kept = try setAside(f)
            XCTAssertEqual(kept.count, 1, f)
            XCTAssertEqual(try kept.first.map { try Data(contentsOf: $0) }, junk, f)
        }
    }

    func testAMissingFileIsNotDamaged() throws {
        XCTAssertNil(SafeFile.load([Int].self, from: dir.appendingPathComponent("none.json")))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    func testUnreadableAnswersAreKeptAndTheRestStillLoad() throws {
        let file = dir.appendingPathComponent("training.jsonl")
        let group = app(0)
        let stats = HabitStore(directory: dir.appendingPathComponent("h")).stats(for: "a", now: t0)
        let good = TrainingExample(date: t0, features: FeatureVector.make(group: group, stats: stats, cpuAverage: 0, playingAudio: false, now: t0),
                                   label: .keep, source: "test")
        DeadweightModel(directory: dir).add(good)
        SafeFile.append(Data("torn {".utf8), to: file)
        SafeFile.append(Data("{}".utf8), to: file)
        DeadweightModel(directory: dir).add(good)
        XCTAssertEqual(DeadweightModel(directory: dir).examples.count, 2)
        let kept = try setAside("training")
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try kept.first.map { try String(contentsOf: $0, encoding: .utf8) }, "torn {\n{}\n")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("torn"))
    }

    // MARK: Notifications

    func testNotificationTrouble() {
        var h = NotificationHealth()
        XCTAssertNil(h.trouble)
        h.sent(failed: true); XCTAssertEqual(h.trouble, .failing)
        h.sent(failed: false); XCTAssertNil(h.trouble)
        h.allowed(false); XCTAssertEqual(h.trouble, .off)
        h.allowed(true); XCTAssertNil(h.trouble)
        h.sent(failed: true, notAllowed: true); XCTAssertEqual(h.trouble, .off)
        h.sent(failed: false); XCTAssertNil(h.trouble)
    }
}
