import XCTest
@testable import RamCleanCore

/// Restarts aren't answers, the model earns its weight, ignored suggestions space out, memory
/// alerts wait for pressure, the log is tidied and Undo survives a restart.
final class SmarterLearningTests: XCTestCase {
    var dir: URL!
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func row(_ id: String, _ label: Label = .deadweight, _ source: String = ManualQuit.source, at date: Date, idle: Double = 90, avg: Double = 1) -> TrainingExample {
        TrainingExample(date: date, features: FeatureVector(bundleID: id, memoryMB: 500, cpuPercent: 0, minutesSinceActive: idle,
                                                            foregroundMinutesToday: 0, avgDailyMinutes14d: avg, daysUsed14d: avg > 10 ? 10 : 1,
                                                            launches7d: 1, hourOfDay: 10, isWeekend: 0, playingAudio: 0, timesKept: 0, timesQuit: 0),
                        label: label, source: source)
    }

    // MARK: Restarts

    func testAQuickRestartTeachesNothing() {
        var recent = RecentManualQuits()
        recent.quit(row("app", at: at(0)))
        XCTAssertEqual(recent.settled(at: at(60)), [])
        XCTAssertNil(recent.reopened("app", at: at(60)))
        XCTAssertEqual(recent.settled(at: at(600)), [], "dropped, not learned later")
    }

    func testAQuitThatLastsIsLearnedOnceAndReopeningFlipsIt() {
        var recent = RecentManualQuits()
        recent.quit(row("a", at: at(0)))
        recent.quit(row("b", at: at(-30)))
        XCTAssertEqual(recent.settled(at: at(120)).map(\.features.bundleID), ["b", "a"])
        XCTAssertEqual(recent.settled(at: at(130)), [])
        XCTAssertEqual(recent.reopened("a", at: at(600)), at(0))
        XCTAssertNil(recent.reopened("b", at: at(1900)), "over half an hour: it stays a quit")
    }

    func testAReopenedAppCountsAsTodaysAnswer() {
        let rows = [row("a", .keep, ManualQuit.reopenedSource, at: at(0))]
        XCTAssertTrue(ManualQuit.learnedToday("a", in: rows, now: at(60), calendar: utc))
    }

    func testCleanupDropsOldRestartsAndKeepsRealAnswers() {
        func e(_ k: HabitEventKind, _ key: String, _ s: TimeInterval) -> HabitEvent { HabitEvent(date: at(s), kind: k, key: key, name: key) }
        let rows = [
            row("rebuilt", .keep, "regret", at: at(0)),      // back in 5 s
            row("ramclean", .keep, "regret", at: at(0)),     // RamClean quit it, reopened at once: a real regret
            row("later", .keep, "regret", at: at(0)),        // back after 10 min
            row("later", .keep, "regret", at: at(3600)),     // and again the same day
            row("later", .keep, "regret", at: at(86_400)),   // and the next day
            row("tapped", .deadweight, "window", at: at(0)),
        ]
        let events = [e(.launched, "rebuilt", 5), e(.launched, "ramclean", 5), e(.regretRelaunch, "ramclean", 5),
                      e(.launched, "later", 600), e(.launched, "later", 4200), e(.launched, "later", 87_000)]
        let cleaned = RestartCleanup.clean(rows, events: events, calendar: utc)
        XCTAssertEqual(cleaned.map(\.features.bundleID), ["ramclean", "later", "later", "tapped"])
        XCTAssertEqual(cleaned.map(\.source), ["regret", ManualQuit.reopenedSource, ManualQuit.reopenedSource, "window"])
        XCTAssertEqual(RestartCleanup.clean(cleaned, events: events, calendar: utc), cleaned, "running it again changes nothing")
    }

    func testCleanupKeepsACopyOfTheAnswers() throws {
        let model = DeadweightModel(directory: dir)
        model.add(row("rebuilt", .keep, "regret", at: at(0)))
        model.add(row("tapped", .deadweight, "window", at: at(0)))
        let before = try Data(contentsOf: dir.appendingPathComponent("training.jsonl"))
        XCTAssertEqual(model.removeRestarts(events: [HabitEvent(date: at(3), kind: .launched, key: "rebuilt", name: "")]), 1)
        XCTAssertEqual(DeadweightModel(directory: dir).examples.map(\.features.bundleID), ["tapped"])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("training-before-restart-cleanup.jsonl")), before)
        XCTAssertEqual(model.removeRestarts(events: []), 0)
    }

    // MARK: Testing the model

    func testTheNewestFifthOfEachAnswerIsHeldBack() throws {
        let rows = (0..<20).map { row("q\($0)", at: at(Double($0))) } + (0..<15).map { row("k\($0)", .keep, at: at(Double($0))) }
        let (train, test) = try XCTUnwrap(ModelCheck.split(rows.shuffled()))
        XCTAssertEqual(Set(test.map(\.features.bundleID)), ["q16", "q17", "q18", "q19", "k12", "k13", "k14"])
        XCTAssertEqual(train.count + test.count, rows.count)
        XCTAssertNil(ModelCheck.split(Array(rows.prefix(30))), "too few keeps to test on")
    }

    func testAlwaysGuessingTheCommonerAnswerScoresHalf() {
        let rows = (0..<9).map { _ in row("q", at: t0) } + [row("k", .keep, at: t0)]
        XCTAssertEqual(ModelCheck.accuracy(rows) { _ in 0.9 }, 0.5)
        XCTAssertEqual(ModelCheck.accuracy(rows) { $0.bundleID == "q" ? 0.9 : 0.1 }, 1)
    }

    func testWeightIsEarned() {
        func w(_ m: Double, _ r: Double) -> Double { ModelCheck.weight(answers: 400, check: .init(tested: 80, model: m, rules: r)) }
        XCTAssertEqual(w(0.9, 0.7), 0.85, accuracy: 1e-9)
        XCTAssertEqual(w(0.7, 0.7), 0.425, accuracy: 1e-9)
        XCTAssertEqual(w(0.6, 0.8), 0, accuracy: 1e-9)
        XCTAssertEqual(w(0.5, 0.3), 0, accuracy: 1e-9, "no better than guessing")
        XCTAssertEqual(w(0.6, 0.4), 0.425, accuracy: 1e-9, "better than bad rules, but not by itself good")
        XCTAssertEqual(ModelCheck.weight(answers: 400, check: nil), 0.5)
        XCTAssertEqual(ModelCheck.weight(answers: 8, check: nil), 0.2, accuracy: 1e-9)
    }

    func testTheRarerAnswerCountsAsMuchAsTheCommonOne() throws {
        // Ten times as many quits: an app right between the two kinds still comes out even.
        let few = (0..<10).map { _ in row("q", at: t0, idle: 600, avg: 1) } + (0..<10).map { _ in row("k", .keep, at: t0, idle: 30, avg: 60) }
        let many = few + (0..<90).map { _ in row("q", at: t0, idle: 600, avg: 1) }
        for rows in [few, many] {
            let m = try XCTUnwrap(UsageModel.fit(rows))
            let quit = m.probability(rows[0].features), keep = m.probability(rows[10].features)
            XCTAssertGreaterThan(quit, 0.85)
            XCTAssertLessThan(keep, 0.15)
            XCTAssertEqual(quit + keep, 1, accuracy: 0.1)
        }
        XCTAssertNil(UsageModel.fit(Array(few.prefix(10))), "only one kind of answer")
    }

    func testTheModelMovesTheLineButNeverTurnsTheRulesAround() throws {
        // Answers that go against the rules: kept when idle, quit when busy.
        let rows = (0..<10).map { _ in row("q", at: t0, idle: 20, avg: 60) } + (0..<10).map { _ in row("k", .keep, at: t0, idle: 900, avg: 1) }
        let m = try XCTUnwrap(UsageModel.fit(rows))
        XCTAssertGreaterThanOrEqual(m.probability(rows[10].features), m.probability(rows[0].features))
    }

    func testTrainingReportsHowItDidAndSavesIt() throws {
        let model = DeadweightModel(directory: dir)
        // You quit sooner than the rules would: after an hour or so, not half a day.
        for i in 0..<20 {
            model.add(row("quit.me", at: at(Double(i) * 60), idle: 45, avg: 1))
            model.add(row("keep.me", .keep, at: at(Double(i) * 60), idle: 16, avg: 1))
        }
        let s = model.train()
        let check = try XCTUnwrap(s.check, s.message)
        XCTAssertEqual(check.tested, 8)
        XCTAssertGreaterThan(check.model, check.rules)
        XCTAssertEqual(s.modelWeight, 0.85, accuracy: 1e-9)
        XCTAssertEqual(DeadweightModel(directory: dir).status.check, check)
    }

    func testAStatusSavedBeforeChecksStillLoads() throws {
        let old = #"{"examples":9,"message":"x","isTrained":true,"deadweightExamples":4,"keepExamples":5,"modelWeight":0.2}"#
        XCTAssertNil(try JSONDecoder().decode(ModelStatus.self, from: Data(old.utf8)).check)
    }

    // MARK: Backing off

    func testCooldownDoublesPerIgnoredSuggestionUpToAWeek() {
        let p = SuggestionPolicy(prefs: Preferences())
        XCTAssertEqual([0, 1, 2, 3, 4].map { p.cooldown(ignored: $0) / 3600 }, [4, 4, 8, 16, 32])
        XCTAssertEqual(p.cooldown(ignored: 1000), 7 * 86_400)
    }

    func testGapsGrowOnlyWithoutPressure() {
        let p = SuggestionPolicy(prefs: Preferences())
        XCTAssertEqual([0, 2, 3, 6].map { p.gap(ignoredInARow: $0, pressure: .normal) / 60 }, [10, 10, 20, 40])
        XCTAssertEqual(p.gap(ignoredInARow: 1000, pressure: .normal), 4 * 3600)
        XCTAssertEqual(p.gap(ignoredInARow: 1000, pressure: .warning), 600)
    }

    func testIgnoredSuggestionsAreRememberedAndAnsweringClearsThem() {
        let store = HabitStore(directory: dir, now: t0)
        store.recordSuggestion(key: "a", name: "A", detail: "", at: at(0))
        store.recordSuggestion(key: "b", name: "B", detail: "", at: at(10))
        store.recordSuggestion(key: "a", name: "A", detail: "", at: at(20))
        store.save(now: at(20))
        XCTAssertEqual(HabitStore(directory: dir).suggestionHistory(for: "a"), SuggestionHistory(last: at(20), ignored: 2))
        XCTAssertEqual(SuggestionPolicy.ignoredInARow(store.recentEvents), 3)
        store.recordDecision(.kept, key: "a", name: "A", at: at(30))
        XCTAssertNil(store.suggestionHistory(for: "a"))
        XCTAssertEqual(SuggestionPolicy.ignoredInARow(store.recentEvents), 0)
        store.noteClosed(key: "b", at: at(7200))
        XCTAssertNotNil(store.suggestionHistory(for: "b"), "two hours later it's not an answer")
        store.noteClosed(key: "b", at: at(600))
        XCTAssertNil(store.suggestionHistory(for: "b"))
    }

    func testAnAppYouKeepIgnoringIsLeftAlone() {
        let p = SuggestionPolicy(prefs: Preferences())
        let g = AppGroup(id: "a", kind: .app, name: "a", bundleID: "a", bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: 2 << 30, cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
        let a = Assessment(group: g, features: row("a", at: t0).features, score: 0.9, usedModel: false, verdict: .deadweight, cpuAverage: 0)
        let tight = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 14 << 30)
        func pick(after hours: Double) -> Assessment? {
            p.pick(from: [a], system: tight, lastNotified: [:], lastAnyNotification: nil,
                   history: { _ in SuggestionHistory(last: self.t0, ignored: 3) }, now: at(hours * 3600))
        }
        XCTAssertNil(pick(after: 15))
        XCTAssertNotNil(pick(after: 17))
    }

    // MARK: Memory alerts

    func testAFullMacWithNoPressureIsLeftInPeace() {
        func due(_ used: Double, _ p: MemoryPressure) -> [Resource] {
            var m = ThresholdMonitor(prefs: Preferences())
            return m.update(SystemSnapshot(totalMemory: 1000, usedMemory: UInt64(used * 1000), pressure: p, diskTotal: 100, diskFree: 50), now: t0)
        }
        XCTAssertEqual(due(0.90, .normal), [])
        XCTAssertEqual(due(0.90, .warning), [.memory])
        XCTAssertEqual(due(0.96, .normal), [.memory])
        XCTAssertEqual(due(0.70, .warning), [])
        XCTAssertEqual(due(0.70, .critical), [.memory])
    }

    // MARK: The log

    func testABurstOfOpeningsIsLoggedOnce() {
        let store = HabitStore(directory: dir, now: t0)
        for s in [0.0, 0, 1, 30] { store.recordLaunch(key: "a", name: "A", at: at(s)) }
        store.log(.terminated, key: "a", name: "A", at: at(31))
        store.recordLaunch(key: "a", name: "A", at: at(61))
        XCTAssertEqual(store.recentEvents.map(\.kind), [.launched, .terminated, .launched])
        XCTAssertEqual(store.habits["a"]?.launchesByDay.values.reduce(0, +), 5, "every launch still counts toward habits")
    }

    func testABusyDayOfAppsOpeningDoesNotPushOutSuggestions() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let store = HabitStore(directory: dir)
        store.log(.kept, key: "a", name: "A", at: start)
        store.log(.suggested, key: "a", name: "A", at: start.addingTimeInterval(1))
        for i in 0..<(HabitStore.maxRecent + 50) {
            store.log(.launched, key: "app\(i)", name: "App", at: start.addingTimeInterval(Double(i) + 2))
        }
        for events in [store.recentEvents, HabitStore(directory: dir).recentEvents] {
            XCTAssertEqual(events.count, HabitStore.maxRecent + 2)
            XCTAssertEqual(events.prefix(2).map(\.kind), [.kept, .suggested])
            XCTAssertEqual(events[2].key, "app50")
            XCTAssertEqual(events.last?.key, "app\(HabitStore.maxRecent + 49)")
            XCTAssertEqual(SuggestionPolicy.ignoredInARow(events), 1)
        }
    }

    func testTidyingKeepsEveryAnswer() throws {
        let store = HabitStore(directory: dir, now: at(-200 * 86_400))
        func day(_ d: Double) -> Date { at(-d * 86_400) }
        store.log(.launched, key: "a", name: "old open", at: day(20))
        store.log(.suggested, key: "a", name: "old ask", at: day(100))
        store.log(.quitBySuggestion, key: "a", name: #"tricky "kind":"launched" name"#, at: day(199))
        store.log(.suggested, key: "a", name: "ask", at: day(20))
        store.log(.launched, key: "b", name: "open", at: day(2))
        store.tidyLogIfDue(now: t0)
        XCTAssertEqual(HabitStore.allEvents(in: dir).map(\.kind), [.quitBySuggestion, .suggested, .launched])
        store.log(.kept, key: "b", name: "B", at: t0)
        XCTAssertEqual(HabitStore.allEvents(in: dir).count, 4, "still appends after being rewritten")
    }

    func testAnEnormousLogLosesItsOldestLines() {
        let line = #"{"date":"2027-01-10T00:00:00Z","kind":"kept","key":"a","name":"\#(String(repeating: "x", count: 1000))"}"# + "\n"
        let kept = HabitStore.tidied(Data(String(repeating: line, count: 6000).utf8), now: t0)
        XCTAssertLessThan(kept.count, HabitStore.maxLogBytes)
        XCTAssertGreaterThan(kept.count, HabitStore.maxLogBytes / 3)
        XCTAssertTrue(kept.starts(with: Data("{\"date\"".utf8)))
    }

    // MARK: Undo

    func trashed(_ name: String, exists: Bool = true) throws -> TrashedItem {
        let url = dir.appendingPathComponent("trash-" + name)
        if exists { try Data().write(to: url) }
        return TrashedItem(item: DiskItem(name: name, path: "/projects/\(name)", bytes: 1 << 30, kind: .buildArtifact, reason: ""), inTrash: url)
    }

    func testUndoSurvivesARestart() throws {
        let url = dir.appendingPathComponent("undo.json")
        let made = try XCTUnwrap(AutoCleanUndo.after(nil, quit: [QuitApp(key: "k", name: "K", bytes: 1 << 30)],
                                                     trashed: [trashed("here"), trashed("emptied", exists: false)], trigger: .scheduled, at: t0))
        AutoCleanUndo.save(made.undo, to: url)
        let loaded = try XCTUnwrap(AutoCleanUndo.load(from: url, now: at(3600)))
        XCTAssertEqual(loaded.trashed.map(\.item.name), ["here"], "what's left the Trash can't be put back")
        XCTAssertEqual(loaded.apps, ["k"])
        XCTAssertNil(AutoCleanUndo.load(from: url, now: at(8 * 86_400)))
        AutoCleanUndo.save(nil, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testALaterCleanJoinsTheEarlierUndo() throws {
        let a = QuitApp(key: "a", name: "A", bytes: 1 << 30), b = QuitApp(key: "b", name: "B", bytes: 1 << 30)
        let first = try XCTUnwrap(AutoCleanUndo.after(nil, quit: [a], trashed: [trashed("x")], trigger: .scheduled, at: t0))
        XCTAssertNil(AutoCleanUndo.after(first.undo, quit: [], trashed: [], trigger: .appSweep, at: at(900)))
        let second = try XCTUnwrap(AutoCleanUndo.after(first.undo, quit: [a, b], trashed: [], trigger: .appSweep, at: at(900)))
        XCTAssertEqual(second.undo.apps, ["a", "b"])
        XCTAssertEqual(second.undo.trashed.count, 1)
        XCTAssertFalse(second.notice.body.contains("Trash"), "the notice is about this clean only")
        XCTAssertTrue(second.undo.body.contains("Trash"))
        XCTAssertNil(try second.undo.without([trashed("x")])?.trashed.first)
        XCTAssertEqual(try second.undo.without([trashed("other")]), second.undo)
    }

    // MARK: Leftovers

    func testLeftoversAreFoundByExactNameOnly() throws {
        let fm = FileManager.default
        for f in ["Application Support/com.acme.Notes", "Application Support/Notes", "Application Support/com.acme.NotesPro",
                  "Containers/com.acme.Notes", "Group Containers/com.acme.Notes", "Caches/com.acme.Other"] {
            try fm.createDirectory(at: dir.appendingPathComponent(f), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: dir.appendingPathComponent("Preferences/ByHost"), withIntermediateDirectories: true)
        let id = UUID().uuidString
        for f in ["com.acme.Notes.plist", "com.acme.Notes.helper.plist", "ByHost/com.acme.Notes.\(id).plist", "ByHost/com.acme.Notes.helper.\(id).plist"] {
            try Data().write(to: dir.appendingPathComponent("Preferences/" + f))
        }
        let found = AppLeftovers.find(bundleID: "com.acme.Notes", appName: "Notes", library: dir).map { $0.path.replacingOccurrences(of: dir.path + "/", with: "") }
        XCTAssertEqual(Set(found), ["Application Support/com.acme.Notes", "Application Support/Notes", "Containers/com.acme.Notes",
                                    "Preferences/com.acme.Notes.plist", "Preferences/ByHost/com.acme.Notes.\(id).plist"])
    }

    func testUnsafeNamesFindNothing() throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Application Support/Google"), withIntermediateDirectories: true)
        for id in ["", "Notes", "..", "com..x", "../com.x", "com.apple.mail", "com.x/../../y"] {
            XCTAssertEqual(AppLeftovers.find(bundleID: id, appName: "Google", library: dir), [], id)
        }
        XCTAssertEqual(AppLeftovers.find(bundleID: "com.acme.x", appName: "Google", library: dir), [], "a folder several apps share")
        XCTAssertEqual(AppLeftovers.find(bundleID: "com.acme.x", appName: "", library: dir), [])
    }
}

/// The choices moved out of `AppModel`.
final class DecisionTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testQuitRisk() {
        XCTAssertNil(QuitRisk.reason(unsaved: false, front: false))
        XCTAssertTrue(QuitRisk.reason(unsaved: true, front: false)!.contains("unsaved"))
        XCTAssertTrue(QuitRisk.reason(unsaved: false, front: true)!.contains("using it"))
    }

    func testQuittingAProtectedAppWarnsOnlyAboutWorkItWouldStop() {
        func ask(_ p: ProtectionReason, unsaved: Bool = false) -> String? { QuitRisk.reason(unsaved: unsaved, front: false, protection: p) }
        XCTAssertTrue(ask(.hostsCommandLine(["claude"]))!.contains("claude"))
        XCTAssertTrue(ask(.busy(.building(tool: "swiftc")))!.contains("swiftc"))
        XCTAssertNotNil(ask(.busyWork(cpu: 80)))
        for p in [ProtectionReason.alwaysKeep, .recentlyUsed(minutes: 2), .learning(minutes: 1), .menuBarUtility] { XCTAssertNil(ask(p)) }
        let both = ask(.busy(.playingAudio), unsaved: true)!
        XCTAssertTrue(both.contains("unsaved") && both.contains("Playing audio"))
    }

    func testRecentReadingsKeepThreeMinutesAndPlaceThemByTime() {
        var r = RecentReadings()
        func add(_ s: TimeInterval, _ used: UInt64) { r.add(SystemSnapshot(totalMemory: 100, usedMemory: used, cpuPercent: 250), at: at(s)) }
        XCTAssertTrue(r.points(\.memory).isEmpty)
        add(0, 10); add(100, 40); add(190, 50)
        XCTAssertEqual(r.readings.map(\.memory), [0.4, 0.5]) // the first is over 3 minutes old
        XCTAssertEqual(r.points(\.memory), [.init(x: 0.5, y: 0.4), .init(x: 1, y: 0.5)])
        XCTAssertEqual(r.points(\.cpu).last?.y, 1) // never off the graph
        add(20, 30) // the clock went back
        XCTAssertEqual(r.readings.count, 1)
    }

    func testYouCanQuitAnyAppButRamCleanAndTheDesktop() {
        func can(_ path: String?, _ kind: GroupKind = .app, id: String = "x") -> Bool {
            ProtectionRules.canQuit(AppGroup(id: path ?? "p", kind: kind, name: "X", bundleID: id, bundlePath: path, mainPID: 1, pids: [1],
                                             memoryBytes: 1, cpuPercent: 0, hostedCommands: ["claude"], hostedCPUPercent: 0), selfBundleID: "me")
        }
        XCTAssertTrue(can("/Applications/Terminal.app"))
        XCTAssertTrue(can("/Applications/Dropbox.app", .menuBar))
        XCTAssertTrue(can("/System/Applications/System Settings.app", id: "com.apple.systempreferences"))
        XCTAssertFalse(can("/Applications/RamClean.app", id: "me"))
        XCTAssertFalse(can("/System/Library/CoreServices/Dock.app", .menuBar))
        XCTAssertFalse(can("/usr/libexec/thing", .background))
        XCTAssertFalse(can(nil, .commandLine))
    }

    func testQuittingByChoiceCountsAsFreedButTeachesNothing() {
        let e = HabitEvent(date: t0, kind: .quitByChoice, key: "a", name: "A", detail: nil, bytes: 5)
        let s = WeeklySummary.make(events: [e], interval: DateInterval(start: at(-10), end: at(10)))
        XCTAssertEqual(s.quits, 1)
        XCTAssertEqual(s.memoryFreed, 5)
        XCTAssertEqual(s.accepted, 0)
    }

    func testForceQuitIsOfferedAfterThreeSilencesOrAtTheDeadline() {
        var w = ForceQuitWatch(asked: t0, after: 10)
        XCTAssertFalse(w.offer(responding: false, now: at(1)))
        XCTAssertFalse(w.offer(responding: false, now: at(2)))
        XCTAssertFalse(w.offer(responding: true, now: at(3)), "it answered: start counting again")
        XCTAssertFalse(w.offer(responding: false, now: at(4)))
        XCTAssertFalse(w.offer(responding: false, now: at(5)))
        XCTAssertTrue(w.offer(responding: false, now: at(6)))
        var busy = ForceQuitWatch(asked: t0, after: 10)
        XCTAssertTrue(busy.offer(responding: true, now: at(10)))
    }

    func testWhatAQuitTeaches() {
        let r = KillRecord(key: "a", name: "A", killedAt: t0, source: "window")
        func f(_ o: KillOutcome, auto: Bool) -> KillFollowUp { KillFollowUp(r, o, automatic: auto, now: at(300)) }
        XCTAssertEqual(f(.relaunched, auto: false), KillFollowUp(r, .relaunched, automatic: false, now: at(300)))
        XCTAssertEqual(f(.relaunched, auto: false).kind, .regretRelaunch)
        XCTAssertEqual(f(.relaunched, auto: false).detail, "Reopened 5 min after RamClean quit it")
        XCTAssertEqual(f(.relaunched, auto: true).kind, .autoReopened)
        XCTAssertEqual([f(.relaunched, auto: false), f(.stayedClosed, auto: false), f(.neverQuit, auto: false)].map(\.lesson), [.keep, .none, .takeBack])
        XCTAssertEqual([f(.relaunched, auto: true), f(.stayedClosed, auto: true), f(.neverQuit, auto: true)].map(\.lesson), [.keep, .none, .none],
                       "the model never learns from its own picks")
    }

    func testWhereADiskAlertLooks() {
        XCTAssertEqual(DiskAlertSource.choose(scannedAt: nil, scanning: false, now: t0), .waitForScan)
        XCTAssertEqual(DiskAlertSource.choose(scannedAt: at(-3600), scanning: false, now: t0), .current)
        XCTAssertEqual(DiskAlertSource.choose(scannedAt: at(-3600), scanning: true, now: t0), .savedThenRescan)
        XCTAssertEqual(DiskAlertSource.choose(scannedAt: at(-7 * 3600), scanning: false, now: t0), .savedThenRescan)
    }

    func testForecastWarnsOnceADayWithinThreeDays() {
        XCTAssertTrue(DiskForecastAlert.isDue(enabled: true, fullInDays: 2, lastSent: nil, now: t0))
        XCTAssertFalse(DiskForecastAlert.isDue(enabled: true, fullInDays: 2, lastSent: at(-3600), now: t0))
        XCTAssertTrue(DiskForecastAlert.isDue(enabled: true, fullInDays: 2, lastSent: at(-86_400), now: t0))
        XCTAssertFalse(DiskForecastAlert.isDue(enabled: true, fullInDays: 4, lastSent: nil, now: t0))
        XCTAssertFalse(DiskForecastAlert.isDue(enabled: true, fullInDays: nil, lastSent: nil, now: t0))
        XCTAssertFalse(DiskForecastAlert.isDue(enabled: false, fullInDays: 1, lastSent: nil, now: t0))
    }

    func testMovingAFile() {
        let folder = URL(fileURLWithPath: "/Volumes/Big")
        let taken: Set<String> = ["/Volumes/Big/trip.mov", "/Volumes/Big/trip 2.mov", "/Volumes/Big/notes"]
        func dest(_ name: String) -> String { MovePlan.destination(for: URL(fileURLWithPath: "/a/" + name), in: folder) { taken.contains($0.path) }.path }
        XCTAssertEqual(dest("new.mov"), "/Volumes/Big/new.mov")
        XCTAssertEqual(dest("trip.mov"), "/Volumes/Big/trip 3.mov")
        XCTAssertEqual(dest("notes"), "/Volumes/Big/notes 2")
        XCTAssertFalse(MovePlan.fits(size: 1 << 30, free: 1 << 30))
        XCTAssertTrue(MovePlan.fits(size: 1 << 30, free: 2 << 30))
        XCTAssertTrue(MovePlan.fits(size: nil, free: 1))
    }
}
