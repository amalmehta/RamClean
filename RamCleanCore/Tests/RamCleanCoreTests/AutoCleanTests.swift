import XCTest
@testable import RamCleanCore

final class AutoCleanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let roomy = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 6 << 30)
    private let tight = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 14 << 30)
    private let pressured = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 6 << 30, pressure: .warning)

    private func prefs(on: Bool = true) -> Preferences {
        var p = Preferences()
        p.autoCleanEnabled = on
        return p
    }

    private func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    private func assessment(_ name: String, mb: Double, idle: Double, verdict: Verdict = .deadweight,
                            kind: GroupKind = .app) -> Assessment {
        let g = AppGroup(id: name, kind: kind, name: name, bundleID: name, bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: UInt64(mb * 1_048_576), cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: name, memoryMB: mb, cpuPercent: 0, minutesSinceActive: idle, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 0, daysUsed14d: 0, launches7d: 0, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        return Assessment(group: g, features: f, score: 0.9, usedModel: false, verdict: verdict, cpuAverage: 0)
    }

    // MARK: When it runs

    func testOffByDefaultAndNeverRunsWhenOff() {
        XCTAssertFalse(Preferences().autoCleanEnabled)
        XCTAssertEqual(Preferences().autoCleanHours, 6)
        XCTAssertEqual(Preferences().autoCleanIdleMinutes, 60)
        let policy = AutoCleanPolicy(prefs: prefs(on: false))
        XCTAssertNil(policy.due(clock: AutoCleanClock(), system: tight, diskFullInDays: 1, now: now))
    }

    func testFirstRunIsScheduledThenEverySixHours() {
        let policy = AutoCleanPolicy(prefs: prefs())
        XCTAssertEqual(policy.due(clock: AutoCleanClock(), system: roomy, diskFullInDays: nil, now: now),
                       AutoCleanPlan(quitApps: true, clearBuildFolders: true, trigger: .scheduled))
        let sweptJustNow = { [self] (scheduled: Double) in AutoCleanClock(lastScheduled: ago(scheduled), lastApps: ago(0.1), lastDisk: ago(scheduled)) }
        XCTAssertNil(policy.due(clock: sweptJustNow(5.9), system: roomy, diskFullInDays: nil, now: now))
        XCTAssertEqual(policy.due(clock: sweptJustNow(6), system: roomy, diskFullInDays: nil, now: now)?.trigger, .scheduled)
        var p = prefs(); p.autoCleanHours = 12
        XCTAssertNil(AutoCleanPolicy(prefs: p).due(clock: sweptJustNow(11), system: roomy, diskFullInDays: nil, now: now))
    }

    func testAppHalfSweepsEveryFifteenMinutesBetweenFullCleans() {
        let policy = AutoCleanPolicy(prefs: prefs())
        let swept = { [self] (minutes: Double) in AutoCleanClock(lastScheduled: ago(2), lastApps: ago(minutes / 60), lastDisk: ago(2)) }
        XCTAssertEqual(policy.due(clock: swept(15), system: roomy, diskFullInDays: nil, now: now),
                       AutoCleanPlan(quitApps: true, clearBuildFolders: false, trigger: .appSweep))
        XCTAssertNil(policy.due(clock: swept(14), system: roomy, diskFullInDays: nil, now: now))
        // Same sweep, labelled for the notice, when memory is tight or macOS reports pressure.
        XCTAssertEqual(policy.due(clock: swept(15), system: tight, diskFullInDays: nil, now: now)?.trigger, .memoryTight)
        XCTAssertEqual(policy.due(clock: swept(15), system: pressured, diskFullInDays: nil, now: now)?.trigger, .memoryTight)
        // Tight memory doesn't bring it forward any further: the idle wait is the safeguard.
        XCTAssertNil(policy.due(clock: swept(5), system: tight, diskFullInDays: nil, now: now))
    }

    func testDiskForecastBringsTheDiskHalfForward() {
        let policy = AutoCleanPolicy(prefs: prefs())
        let clock = AutoCleanClock(lastScheduled: ago(2), lastApps: ago(0.1), lastDisk: ago(2))
        XCTAssertEqual(policy.due(clock: clock, system: roomy, diskFullInDays: 2.5, now: now),
                       AutoCleanPlan(quitApps: false, clearBuildFolders: true, trigger: .diskForecast))
        XCTAssertNil(policy.due(clock: clock, system: roomy, diskFullInDays: 3.5, now: now))
        XCTAssertNil(policy.due(clock: AutoCleanClock(lastScheduled: ago(2), lastApps: ago(0.1), lastDisk: ago(0.2)), system: roomy, diskFullInDays: 1, now: now))
    }

    func testClockRecordsEachHalf() {
        var clock = AutoCleanClock()
        clock.ran(AutoCleanPlan(quitApps: true, clearBuildFolders: false, trigger: .memoryTight), at: now)
        XCTAssertEqual(clock, AutoCleanClock(lastScheduled: nil, lastApps: now, lastDisk: nil))
        let later = now.addingTimeInterval(900)
        clock.ran(AutoCleanPlan(quitApps: true, clearBuildFolders: false, trigger: .appSweep), at: later)
        XCTAssertEqual(clock, AutoCleanClock(lastScheduled: nil, lastApps: later, lastDisk: nil))
        clock.ran(AutoCleanPlan(quitApps: true, clearBuildFolders: true, trigger: .scheduled), at: now)
        XCTAssertEqual(clock, AutoCleanClock(lastScheduled: now, lastApps: now, lastDisk: now))
    }

    // MARK: What it touches

    func testOnlyIdleBigDeadweightDockAppsAreQuit() {
        let policy = AutoCleanPolicy(prefs: prefs())
        let list = [
            assessment("Figma", mb: 1800, idle: 300),
            assessment("Slack", mb: 900, idle: 125),
            assessment("Pages", mb: 600, idle: 75),
            assessment("Notes", mb: 900, idle: 50),                                  // idle under 1 h
            assessment("Preview", mb: 120, idle: 600),                               // too small to matter
            assessment("Music", mb: 700, idle: 600, verdict: .protected(.busy(.playingAudio))),
            assessment("Xcode", mb: 4000, idle: 600, verdict: .protected(.alwaysKeep)),
            assessment("Mail", mb: 700, idle: 600, verdict: .keep),
            assessment("helper", mb: 700, idle: 600, kind: .background),
        ]
        XCTAssertEqual(policy.appsToQuit(list).map(\.group.name), ["Figma", "Slack", "Pages"])
    }

    func testOnlySafeBuildFoldersThatStillExistAreTrashed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        func folder(_ name: String, writtenDaysAgo days: Double = 60) throws -> String {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: url.path)
            return url.path
        }
        let report = DiskReport(items: [
            DiskItem(name: "old-app › node_modules", path: try folder("a/node_modules"), bytes: 800 << 20, kind: .buildArtifact, reason: ""),
            DiskItem(name: "game › target", path: try folder("b/target"), bytes: 2 << 30, kind: .buildArtifact, reason: ""),
            DiskItem(name: "gone › build", path: dir.appendingPathComponent("c/build").path, bytes: 1 << 30, kind: .buildArtifact, reason: ""),
            DiskItem(name: "careful › .build", path: try folder("d/.build"), bytes: 1 << 30, kind: .buildArtifact, reason: "", caution: "Check first"),
            DiskItem(name: "npm cache", path: try folder("npm"), bytes: 3 << 30, kind: .cache, reason: ""),
            DiskItem(name: "film.mov", path: try folder("film.mov"), bytes: 9 << 30, kind: .largeFile, reason: ""),
            DiskItem(name: "empty › dist", path: try folder("e/dist"), bytes: 0, kind: .buildArtifact, reason: ""),
            // Listed as old by the scan, but a build wrote to it since: active work, left alone.
            DiskItem(name: "revived › .next", path: try folder("f/.next", writtenDaysAgo: 0.01), bytes: 1 << 30, kind: .buildArtifact, reason: ""),
        ], scannedAt: now)
        let policy = AutoCleanPolicy(prefs: prefs())
        XCTAssertEqual(Set(policy.foldersToTrash(report, now: now).map(\.name)), ["old-app › node_modules", "game › target"])
    }

    // MARK: The notification

    func testSummaryNamesWhatWasDoneAndStaysQuietWhenNothingWas() throws {
        XCTAssertNil(AutoCleanSummary.text(quit: [], trashed: [], trigger: .scheduled))
        let folders = [DiskItem(name: "a", path: "/a", bytes: 1_000_000_000, kind: .buildArtifact, reason: ""),
                       DiskItem(name: "b", path: "/b", bytes: 500_000_000, kind: .buildArtifact, reason: "")]
        let t = try XCTUnwrap(AutoCleanSummary.text(quit: [("Figma", 2 << 30), ("Slack", 1 << 30)], trashed: folders, trigger: .scheduled))
        XCTAssertEqual(t.title, "Freed 3 GB of memory and 1.5 GB of disk")
        XCTAssertEqual(t.body, "Quit Figma and Slack (idle, marked deadweight); moved 2 old project build folders to the Trash.")
        let m = try XCTUnwrap(AutoCleanSummary.text(quit: [("Figma", 2 << 30)], trashed: [], trigger: .memoryTight))
        XCTAssertEqual(m.body, "Memory was getting tight. Quit Figma (idle, marked deadweight).")
        let sweep = try XCTUnwrap(AutoCleanSummary.text(quit: [("Figma", 2 << 30)], trashed: [], trigger: .appSweep))
        XCTAssertEqual(sweep.body, "Quit Figma (idle, marked deadweight).")
        let d = try XCTUnwrap(AutoCleanSummary.text(quit: [], trashed: [folders[0]], trigger: .diskForecast))
        XCTAssertEqual(d.body, "The disk was on course to fill. Moved 1 old project build folder to the Trash.")
        XCTAssertEqual(AutoCleanSummary.list(["A", "B", "C", "D", "E"]), "A, B and 3 more")
    }

    // MARK: Learning: an automatic quit isn't your answer

    func testAutoQuitsCountAsFreedButNotAsYourAnswers() {
        let t0 = now
        func e(_ m: Double, _ kind: HabitEventKind, _ key: String, bytes: UInt64? = nil) -> HabitEvent {
            HabitEvent(date: t0.addingTimeInterval(m * 60), kind: kind, key: key, name: key, bytes: bytes)
        }
        let events = [
            e(0, .quitBySuggestion, "Slack", bytes: 1 << 30),  // your answer: quit
            e(60, .autoQuit, "Slack", bytes: 1 << 30),          // automatic, then it never quit
            e(91, .neverQuit, "Slack"),
            e(100, .autoQuit, "Figma", bytes: 2 << 30),         // automatic, reopened: a keep
            e(110, .autoReopened, "Figma"),
            e(120, .autoQuit, "Zoom", bytes: 1 << 29),          // automatic, stayed closed
            e(150, .stayedClosed, "Zoom"),
        ]
        let week = DateInterval(start: t0.addingTimeInterval(-60), duration: 7 * 86_400)
        let s = WeeklySummary.make(events: events, interval: week)
        XCTAssertEqual(s.accepted, 1, "only your own Quit counts as accepting a suggestion")
        XCTAssertEqual(s.quits, 3, "your quit, Figma and Zoom; Slack's automatic quit never happened")
        XCTAssertEqual(s.memoryFreed, (1 << 30) + (2 << 30) + (1 << 29))
        XCTAssertEqual(s.reopened, 1)
        let learned = WeeklySummary.learned(events)
        XCTAssertEqual(learned["Slack"]?.label, .deadweight, "the automatic quit that didn't happen doesn't take back your answer")
        XCTAssertEqual(learned["Slack"]?.quits, 1)
        XCTAssertEqual(learned["Figma"]?.label, .keep)
        XCTAssertNil(learned["Zoom"], "staying closed after an automatic quit isn't an answer")
    }

    func testReopeningAfterAnAutoQuitIsAKeepInTheHabitLog() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HabitStore(directory: dir)
        store.recordDecision(.quitBySuggestion, key: "Figma", name: "Figma", at: now)
        store.log(.autoQuit, key: "Figma", name: "Figma", at: now.addingTimeInterval(3600))
        store.recordDecision(.autoReopened, key: "Figma", name: "Figma", at: now.addingTimeInterval(4000))
        let stats = store.stats(for: "Figma", now: now.addingTimeInterval(5000))
        XCTAssertEqual(stats.timesQuit, 1, "the automatic quit isn't counted as yours")
        XCTAssertEqual(stats.regrets, 1)
        XCTAssertEqual(stats.recentAnswers, [.quit, .kept], "your quit stays; the reopen adds a keep")
    }

    // MARK: Saved settings

    func testOldDefaultIdleWaitMovesToOneHourOnce() throws {
        func decode(_ json: String) throws -> Preferences { try JSONDecoder().decode(Preferences.self, from: Data(json.utf8)) }
        // Saved before the change: still the old 2-hour default, so it moves.
        let old = try decode(#"{"autoCleanIdleMinutes": 120, "autoCleanHours": 6}"#)
        XCTAssertEqual(old.autoCleanIdleMinutes, 60)
        XCTAssertEqual(old.revision, Preferences.currentRevision)
        // Picked 2 hours in Settings after the change: stays.
        XCTAssertEqual(try decode(#"{"autoCleanIdleMinutes": 120, "revision": 1}"#).autoCleanIdleMinutes, 120)
        // Anything else is left alone, and a save/load round trip changes nothing.
        XCTAssertEqual(try decode(#"{"autoCleanIdleMinutes": 30}"#).autoCleanIdleMinutes, 30)
        var picked = Preferences(); picked.autoCleanIdleMinutes = 120
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(picked)), picked)
    }

    // MARK: Making room for a heavy app

    private func system(used: Double, pressure: MemoryPressure = .normal) -> SystemSnapshot {
        SystemSnapshot(totalMemory: 1000, usedMemory: UInt64(used * 10), pressure: pressure)
    }

    func testMakeRoomNeedsAHeavyAppFillingMemoryAndAutoCleanOn() {
        var prefs = Preferences(); prefs.autoCleanEnabled = true
        let policy = AutoCleanPolicy(prefs: prefs)
        XCTAssertTrue(policy.isHeavy(bundleID: "com.apple.dt.Xcode", lastSeenMB: nil), "a work tool")
        XCTAssertTrue(policy.isHeavy(bundleID: "com.figma.Desktop", lastSeenMB: 1500))
        XCTAssertFalse(policy.isHeavy(bundleID: "com.apple.TextEdit", lastSeenMB: 300))
        XCTAssertFalse(policy.isHeavy(bundleID: nil, lastSeenMB: nil))

        let plan = policy.makeRoom(heavy: true, clock: AutoCleanClock(), system: system(used: 66), now: now)
        XCTAssertEqual(plan, AutoCleanPlan(quitApps: true, clearBuildFolders: false, trigger: .makeRoom))
        XCTAssertNil(policy.makeRoom(heavy: true, clock: AutoCleanClock(), system: system(used: 60), now: now), "plenty of memory left")
        XCTAssertNotNil(policy.makeRoom(heavy: true, clock: AutoCleanClock(), system: system(used: 40, pressure: .warning), now: now))
        XCTAssertNil(policy.makeRoom(heavy: false, clock: AutoCleanClock(), system: system(used: 90), now: now))
        XCTAssertNil(AutoCleanPolicy(prefs: Preferences()).makeRoom(heavy: true, clock: AutoCleanClock(), system: system(used: 90), now: now),
                     "automatic clean is off")
    }

    func testMakeRoomAtMostEveryTenMinutesOnItsOwnClock() {
        var prefs = Preferences(); prefs.autoCleanEnabled = true
        let policy = AutoCleanPolicy(prefs: prefs)
        var clock = AutoCleanClock(lastScheduled: ago(1), lastApps: ago(0.2))
        let plan = policy.makeRoom(heavy: true, clock: clock, system: system(used: 80), now: now)!
        clock.ran(plan, at: now)
        XCTAssertEqual(clock.lastMakeRoom, now)
        XCTAssertEqual(clock.lastApps, ago(0.2), "the regular sweep keeps its own schedule")
        XCTAssertNil(policy.makeRoom(heavy: true, clock: clock, system: system(used: 80), now: now.addingTimeInterval(599)))
        XCTAssertNotNil(policy.makeRoom(heavy: true, clock: clock, system: system(used: 80), now: now.addingTimeInterval(600)))
        // A clock saved before this existed still loads.
        let old = try! JSONDecoder().decode(AutoCleanClock.self, from: Data("{}".utf8))
        XCTAssertNil(old.lastMakeRoom)
    }

    func testMakeRoomTakesSmallerAppsButKeepsTheIdleWaitAndSkipsTheNewApp() {
        var prefs = Preferences(); prefs.autoCleanEnabled = true
        let policy = AutoCleanPolicy(prefs: prefs)
        let list = [
            assessment("Big", mb: 900, idle: 90),
            assessment("Small", mb: 150, idle: 90),
            assessment("Tiny", mb: 99, idle: 90),
            assessment("Recent", mb: 900, idle: 59),
            assessment("Kept", mb: 900, idle: 90, verdict: .keep),
            assessment("Front", mb: 900, idle: 90, verdict: .protected(.frontmost)),
            assessment("Xcode", mb: 900, idle: 90),
        ]
        XCTAssertEqual(policy.appsToQuit(list).map(\.group.name), ["Big", "Xcode"], "the regular sweep is unchanged")
        XCTAssertEqual(policy.appsToQuit(list, minMB: AutoCleanPolicy.makeRoomMinMB, excluding: "Xcode").map(\.group.name), ["Big", "Small"])
        // A size floor someone set below 100 MB still wins.
        prefs.minAppMemoryMB = 50
        XCTAssertEqual(AutoCleanPolicy(prefs: prefs).appsToQuit(list, minMB: 100, excluding: "Xcode").map(\.group.name), ["Big", "Small", "Tiny"])
    }

    func testMakeRoomNoticeNamesTheApp() {
        let text = AutoCleanSummary.text(quit: [("Slack", 600 * 1_048_576)], trashed: [], trigger: .makeRoom, madeRoomFor: "Xcode")
        XCTAssertEqual(text?.body, "Made room for Xcode. Quit Slack (idle, marked deadweight).")
        let undo = AutoCleanUndo.after(nil, quit: [QuitApp(key: "slack", name: "Slack", bytes: 600 * 1_048_576)], trashed: [],
                                       trigger: .makeRoom, madeRoomFor: "Xcode", at: now)
        XCTAssertEqual(undo?.notice.body, "Made room for Xcode. Quit Slack (idle, marked deadweight).")
        XCTAssertEqual(undo?.undo.apps, ["slack"])
    }

    // MARK: Fewer questions while it cleans by itself

    func testNoQuitQuestionForAnAppTheSweepWillTake() {
        var prefs = Preferences()
        let tight = system(used: 90)
        let big = assessment("Slack", mb: 900, idle: 30)
        func pick(_ list: [Assessment], _ s: SystemSnapshot) -> String? {
            SuggestionPolicy(prefs: prefs).pick(from: list, system: s, lastNotified: [:], lastAnyNotification: nil, now: now)?.group.name
        }
        XCTAssertEqual(pick([big], tight), "Slack", "automatic clean off: asked as before")
        prefs.autoCleanEnabled = true
        XCTAssertNil(pick([big], tight), "the sweep quits it at an hour idle, so no question")
        XCTAssertEqual(pick([big], system(used: 90, pressure: .warning)), "Slack", "macOS says memory is short: ask now")
        XCTAssertEqual(pick([big], system(used: 50, pressure: .critical)), "Slack")
    }

    func testStillAsksAboutWhatTheSweepNeverTakes() {
        var prefs = Preferences(); prefs.autoCleanEnabled = true
        let policy = SuggestionPolicy(prefs: prefs)
        let calm = system(used: 50)
        // A small app burning CPU: under the sweep's size floor, so nothing else would deal with it.
        var smallHog = assessment("Widget", mb: 120, idle: 30); smallHog.cpuAverage = 90
        XCTAssertEqual(policy.pick(from: [smallHog], system: calm, lastNotified: [:], lastAnyNotification: nil, now: now)?.group.name, "Widget")
        XCTAssertFalse(policy.leftToAutoClean(smallHog, system: calm))
        // A big one burning CPU is the sweep's to take.
        var bigHog = assessment("Chrome", mb: 2000, idle: 30); bigHog.cpuAverage = 90
        XCTAssertNil(policy.pick(from: [bigHog], system: calm, lastNotified: [:], lastAnyNotification: nil, now: now))
        // A menu bar app (when those are included) is never swept, so it's still asked about.
        let menu = assessment("Helper", mb: 900, idle: 30, kind: .menuBar)
        XCTAssertFalse(policy.leftToAutoClean(menu, system: calm))
        XCTAssertEqual(policy.pick(from: [menu], system: system(used: 90), lastNotified: [:], lastAnyNotification: nil, now: now)?.group.name, "Helper")
    }
}
