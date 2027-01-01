import XCTest
@testable import RamCleanCore

final class LighterChecksTests: XCTestCase {
    private var dir: URL!
    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("Lighter-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: Schedule

    func testCalmChecksAreFurtherApartButNeverFasterThanTheSetting() {
        XCTAssertEqual(CheckSchedule(every: 15, lowPower: false, away: false, calm: true).interval, 30)
        XCTAssertEqual(CheckSchedule(every: 120, lowPower: false, away: false, calm: true).interval, 120)
        XCTAssertEqual(CheckSchedule(every: 15, lowPower: false, away: true, calm: true).interval, 60)
    }

    func testCalmMeansWellClearOfEveryLine() {
        func s(_ mem: UInt64, cpu: Double = 10, _ p: MemoryPressure = .normal) -> SystemSnapshot {
            SystemSnapshot(totalMemory: 100, usedMemory: mem, pressure: p, cpuPercent: cpu)
        }
        let prefs = Preferences()
        XCTAssertTrue(CheckSchedule.isCalm(s(60), prefs: prefs))
        XCTAssertFalse(CheckSchedule.isCalm(s(76), prefs: prefs), "close to the 80% line")
        XCTAssertFalse(CheckSchedule.isCalm(s(60, .warning), prefs: prefs))
        XCTAssertFalse(CheckSchedule.isCalm(s(60, cpu: 90), prefs: prefs))
    }

    func testTrainingWaitsOnlyWhenThereArePlentyOfAnswers() {
        func d(_ n: Int, _ ago: TimeInterval?) -> TimeInterval {
            TrainingSchedule.delay(answers: n, lastTrained: ago.map { t0 - $0 }, now: t0)
        }
        XCTAssertEqual(d(20, 5), 15)
        XCTAssertEqual(d(800, nil), 15, "first since launch")
        XCTAssertEqual(d(800, 60), 840)
        XCTAssertEqual(d(800, 5000), 15)
        XCTAssertEqual(d(800, -60), 15, "the clock went back")
    }

    func testCPUAverageForgetsOldReadings() {
        var h = CPUHistory()
        func g(_ cpu: Double) -> [AppGroup] {
            [AppGroup(id: "a", kind: .app, name: "A", bundleID: "a", bundlePath: nil, mainPID: 1, pids: [1],
                      memoryBytes: 1, cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: 0)]
        }
        _ = h.record(g(100), now: t0)
        _ = h.record(g(10), now: t0 + 120)
        XCTAssertEqual(h.record(g(20), now: t0 + 200)["a"]!, 15, accuracy: 0.001)
    }

    // MARK: Processes

    func testOnlyMacOSServicesRest() {
        XCTAssertTrue(ProcessSampler.isSystemService("/usr/libexec/trustd"))
        XCTAssertTrue(ProcessSampler.isSystemService("/System/Library/PrivateFrameworks/X.framework/xd"))
        for p in ["/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", "/usr/bin/clang", "/bin/zsh",
                  "/System/Applications/Music.app/Contents/MacOS/Music", "/opt/homebrew/bin/node", ""] {
            XCTAssertFalse(ProcessSampler.isSystemService(p), p)
        }
    }

    func testRestingProcessesAreReusedAndNoneAreLost() {
        let sampler = ProcessSampler()
        _ = sampler.sample(); _ = sampler.sample()
        let all = sampler.freshReads
        let third = sampler.sample()
        XCTAssertLessThan(sampler.freshReads, all * 9 / 10)
        XCTAssertEqual(Set(third.map(\.pid)).count, third.count)
        XCTAssertTrue(third.contains { ProcessSampler.isSystemService($0.path) && $0.footprintBytes > 0 })
    }

    func testTreeSurvivesACycle() {
        func p(_ pid: Int32, _ ppid: Int32) -> ProcessSnapshot { ProcessSnapshot(pid: pid, ppid: ppid, name: "p", path: "/p", footprintBytes: 1) }
        let tree = ProcessTree([p(10, 12), p(11, 10), p(12, 11), p(20, 1), p(30, 30)])
        XCTAssertEqual(tree.descendants(of: [10]), [10, 11, 12])
        XCTAssertEqual(tree.descendants(of: [30]), [30])
    }

    // MARK: Busy signals

    func testAssertionsAreReadOnceAMinuteOrWhenAsked() {
        var reads = 0
        let cache = AssertionCache { reads += 1; return [] }
        for s in stride(from: 0.0, to: 60, by: 15) { _ = cache.read(now: t0 + s) }
        XCTAssertEqual(reads, 1)
        _ = cache.read(now: t0 + 60)
        XCTAssertEqual(reads, 2)
        cache.invalidate(); _ = cache.read(now: t0 + 61)
        XCTAssertEqual(reads, 3)
        _ = cache.read(now: t0) // the clock went back
        XCTAssertEqual(reads, 4)
    }

    func testBusyNowSeesSoundAndSleepAssertions() {
        let awake = PowerAssertion(ownerPID: 5, ownerName: "X", type: "PreventUserIdleSystemSleep", name: "download")
        XCTAssertTrue(BusyNow.isBusy(pids: [4, 5], assertions: [awake], audio: []))
        XCTAssertTrue(BusyNow.isBusy(pids: [7], assertions: [awake], audio: [7]))
        XCTAssertFalse(BusyNow.isBusy(pids: [7], assertions: [awake], audio: [8]))
    }

    /// Seen on 2026-12-26 at a load of 600: Core Audio didn't answer for minutes, and every memory
    /// check waited behind it.
    func testAStuckAudioServerDoesNotHoldUpChecks() {
        // Once opened, it stays open for every later read.
        let gate = DispatchSemaphore(value: 0)
        let monitor = AudioMonitor { gate.wait(); gate.signal(); return [42] }
        XCTAssertEqual(monitor.pids(wait: 0.1), [])
        let start = Date()
        for _ in 0..<50 { _ = monitor.pids(wait: 10) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5, "once it's late, checks stop waiting")
        XCTAssertNil(monitor.fresh(wait: 0.05))
        XCTAssertTrue(BusyNow.isBusy(pids: [7], assertions: [], audio: nil), "not knowing isn't silence")
        gate.signal()
        for _ in 0..<300 where monitor.reads == 0 { usleep(100_000) }
        XCTAssertEqual(monitor.reads, 1, "all those calls shared one read")
        XCTAssertEqual(monitor.fresh(wait: 30), [42])
        XCTAssertEqual(monitor.pids(wait: 30), [42], "and it recovers")
    }

    /// Plays silence and checks that the monitor hears it start and stop from Core Audio's notices:
    /// it only reads again when one arrives, so a missed notice fails this.
    func testAudioMonitorHearsSoundStartAndStop() throws {
        let monitor = AudioMonitor()
        guard monitor.fresh(wait: 60) != nil else { throw XCTSkip("Core Audio isn't answering") }
        // A minute long, so it can't end by itself while a busy Mac catches up.
        let silence = dir.appendingPathComponent("silence.wav")
        try Self.silentWAV(seconds: 60).write(to: silence)
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = ["-v", "0", silence.path]
        try player.run()
        defer { player.terminate() }
        let pid = player.processIdentifier
        func wait(_ playing: Bool, _ source: () -> Set<Int32>) -> Bool {
            for _ in 0..<200 { if source().contains(pid) == playing { return true }; usleep(100_000) }
            return false
        }
        guard wait(true, AudioActivity.pidsPlayingAudio) else { throw XCTSkip("no audio output here") }
        XCTAssertTrue(wait(true, { monitor.pids() }), "heard it start")
        player.terminate()
        XCTAssertTrue(wait(false, { monitor.pids() }), "heard it stop")
        usleep(500_000); _ = monitor.pids()
        let reads = monitor.reads
        for _ in 0..<20 { _ = monitor.pids() }
        XCTAssertLessThanOrEqual(monitor.reads - reads, 2, "quiet checks don't ask Core Audio")
    }

    private static func silentWAV(seconds: UInt32) -> Data {
        let rate: UInt32 = 8000
        let bytes: UInt32 = rate * seconds * 2
        var wav = Data()
        func text(_ t: String) { wav.append(contentsOf: Array(t.utf8)) }
        func long(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func short(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        text("RIFF"); long(36 + bytes); text("WAVEfmt "); long(16)
        short(1); short(1); long(rate); long(rate * 2); short(2); short(16) // 16-bit mono PCM
        text("data"); long(bytes)
        wav.append(Data(count: Int(bytes)))
        return wav
    }

    // MARK: Logs and answers

    func testSummaryEventsGiveTheSameSummary() throws {
        let store = HabitStore(directory: dir, now: t0)
        let kinds: [HabitEventKind] = [.launched, .quitBySuggestion, .terminated, .kept, .thresholdAlert, .movedToTrash, .suggested, .neverQuit, .autoQuit]
        for i in 0..<300 {
            store.log(kinds[i % kinds.count], key: "com.app\(i % 7)", name: "A \"kind\":\"launched\" \(i % 7)", detail: "d", bytes: 10, at: t0 + Double(i) * 3600)
        }
        let week = WeeklySummary.week(containing: t0 + 150 * 3600)
        let all = HabitStore.allEvents(in: dir), counted = HabitStore.summaryEvents(in: dir)
        XCTAssertEqual(all.count, 300)
        XCTAssertLessThan(counted.count, all.count)
        XCTAssertEqual(WeeklySummary.make(events: counted, interval: week), WeeklySummary.make(events: all, interval: week))
    }

    func testRecentEventsAreTheNewestFiveHundred() {
        let store = HabitStore(directory: dir, now: t0)
        for i in 0..<620 { store.log(.launched, key: "k\(i)", name: "n", at: t0 + Double(i)) }
        let again = HabitStore(directory: dir)
        XCTAssertEqual(again.recentEvents.map(\.key), (120..<620).map { "k\($0)" })
        XCTAssertEqual(HabitStore.recentLines(of: Data("a\n\nb\nc".utf8), 2), [Data("b".utf8), Data("c".utf8)])
        XCTAssertEqual(HabitStore.recentLines(of: Data(), 2), [])
    }

    func testAnswersAreCappedKeepingTheRarerKind() {
        let f = FeatureVector(bundleID: "a", memoryMB: 1, cpuPercent: 0, minutesSinceActive: 1, foregroundMinutesToday: 0, avgDailyMinutes14d: 0,
                              daysUsed14d: 0, launches7d: 0, hourOfDay: 1, isWeekend: 0, playingAudio: 0, timesKept: 0, timesQuit: 0)
        let rows = (0..<1500).map { TrainingExample(date: t0 + Double($0), features: f, label: $0 < 150 ? .keep : .deadweight, source: "t") }
        let kept = DeadweightModel.trimmed(rows)
        XCTAssertEqual(kept.filter { $0.label == .keep }.count, 100)
        XCTAssertEqual(kept.filter { $0.label == .deadweight }.count, 1000)
        XCTAssertEqual(kept.map(\.date), kept.map(\.date).sorted())

        let model = DeadweightModel(directory: dir)
        for r in rows.suffix(DeadweightModel.maxExamples + DeadweightModel.trimSlack + 1) { model.add(r) }
        XCTAssertEqual(model.examples.count, 1000)
        XCTAssertEqual(DeadweightModel(directory: dir).examples, model.examples, "the file was trimmed too")
    }

    func testLatestAssertionsNeverWaitForASlowPowerManager() {
        let release = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        let one = [PowerAssertion(ownerPID: 77, ownerName: "Zoom", type: "PreventUserIdleSystemSleep", name: "call")]
        let cache = AssertionCache(interval: 60) { started.signal(); release.wait(); return one }
        let t0 = Date(), begin = Date()
        XCTAssertTrue(cache.latest(now: t0).isEmpty, "nothing yet, and no waiting")
        XCTAssertTrue(cache.latest(now: t0).isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 0.5)
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(started.wait(timeout: .now() + 0.2), .timedOut, "asked once, not once per check")
        release.signal()
        var got: [PowerAssertion] = []
        for _ in 0..<500 where got.isEmpty { got = cache.latest(now: t0.addingTimeInterval(15)); if got.isEmpty { usleep(10_000) } }
        XCTAssertEqual(got.count, one.count)
        XCTAssertFalse(one.isEmpty)
        // Due again a minute later: the old list is handed over while the new one is fetched.
        XCTAssertEqual(cache.latest(now: t0.addingTimeInterval(90)).count, one.count)
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        release.signal()
    }
}
