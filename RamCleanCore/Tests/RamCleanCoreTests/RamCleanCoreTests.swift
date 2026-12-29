import XCTest
@testable import RamCleanCore
import RamCleanTraining

final class GroupingTests: XCTestCase {
    func testBundlePathUsesOutermostApp() {
        let p = "/Applications/Google Chrome.app/Contents/Frameworks/X.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"
        XCTAssertEqual(AppGrouper.bundlePath(for: p), "/Applications/Google Chrome.app")
        XCTAssertNil(AppGrouper.bundlePath(for: "/usr/bin/node"))
    }

    func testHelpersGroupUnderTheirAppAndTerminalHostsClaude() {
        let procs = [
            ProcessSnapshot(pid: 10, ppid: 1, name: "Google Chrome", path: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", footprintBytes: 500 << 20, cpuPercent: 2),
            ProcessSnapshot(pid: 11, ppid: 10, name: "Google Chrome Helper", path: "/Applications/Google Chrome.app/Contents/Frameworks/H.app/Contents/MacOS/Google Chrome Helper", footprintBytes: 300 << 20, cpuPercent: 3),
            ProcessSnapshot(pid: 20, ppid: 1, name: "Terminal", path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", footprintBytes: 100 << 20),
            ProcessSnapshot(pid: 21, ppid: 20, name: "login", path: "/usr/bin/login", footprintBytes: 1 << 20, hasTTY: true),
            ProcessSnapshot(pid: 22, ppid: 21, name: "zsh", path: "/bin/zsh", footprintBytes: 2 << 20, hasTTY: true),
            ProcessSnapshot(pid: 23, ppid: 22, name: "claude", path: "/Users/me/.local/bin/claude", footprintBytes: 400 << 20, cpuPercent: 40, hasTTY: true),
            ProcessSnapshot(pid: 30, ppid: 1, name: "cloudd", path: "/System/Library/PrivateFrameworks/CloudKitDaemon.framework/Support/cloudd", footprintBytes: 50 << 20),
        ]
        let apps = [
            RunningAppInfo(pid: 10, bundleID: "com.google.Chrome", name: "Google Chrome", bundlePath: "/Applications/Google Chrome.app", isRegular: true),
            RunningAppInfo(pid: 20, bundleID: "com.apple.Terminal", name: "Terminal", bundlePath: "/System/Applications/Utilities/Terminal.app", isRegular: true),
        ]
        let groups = AppGrouper.group(procs, apps: apps)
        let chrome = groups.first { $0.bundleID == "com.google.Chrome" }!
        XCTAssertEqual(chrome.pids.sorted(), [10, 11])
        XCTAssertEqual(chrome.memoryBytes, 800 << 20)
        XCTAssertEqual(chrome.cpuPercent, 5, accuracy: 0.001)
        XCTAssertEqual(chrome.kind, .app)

        let terminal = groups.first { $0.bundleID == "com.apple.Terminal" }!
        XCTAssertEqual(terminal.hostedCommands, ["claude"])
        XCTAssertEqual(terminal.hostedCPUPercent, 40, accuracy: 0.001)

        XCTAssertEqual(groups.first { $0.id == "cli:claude" }?.kind, .commandLine)
        XCTAssertEqual(groups.first { $0.id == "proc:cloudd" }?.kind, .background)
    }

    func testDevRuntimesInDifferentProjectsAreSeparateApps() {
        let trip = "/Users/me/code/trip_planner /node_modules/electron/dist/Electron.app"
        let notes = "/Users/me/code/notes/node_modules/electron/dist/Electron.app"
        let procs = [
            ProcessSnapshot(pid: 40, ppid: 1, name: "Electron", path: trip + "/Contents/MacOS/Electron", footprintBytes: 200 << 20),
            ProcessSnapshot(pid: 41, ppid: 40, name: "Electron Helper", path: trip + "/Contents/Frameworks/Electron Helper.app/Contents/MacOS/Electron Helper", footprintBytes: 100 << 20),
            ProcessSnapshot(pid: 50, ppid: 1, name: "Electron", path: notes + "/Contents/MacOS/Electron", footprintBytes: 150 << 20),
        ]
        let apps = [
            RunningAppInfo(pid: 40, bundleID: "com.github.Electron", name: "Electron", bundlePath: trip, isRegular: true),
            RunningAppInfo(pid: 50, bundleID: "com.github.Electron", name: "Electron", bundlePath: notes, isRegular: true),
        ]
        let groups = AppGrouper.group(procs, apps: apps)
        XCTAssertEqual(groups.map(\.name), ["Electron (trip_planner)", "Electron (notes)"])
        XCTAssertEqual(groups.map(\.habitKey), [trip, notes])
        XCTAssertEqual(groups[0].pids.sorted(), [40, 41])
    }

    func testOrdinaryAppsKeepTheirBundleIDAndName() {
        XCTAssertEqual(AppKey.key(bundleID: "com.spotify.client", bundlePath: "/Applications/Spotify.app"), "com.spotify.client")
        XCTAssertEqual(AppKey.key(bundleID: nil, bundlePath: "/opt/Tool.app"), "/opt/Tool.app")
        XCTAssertEqual(AppKey.name("Spotify", bundleID: "com.spotify.client", bundlePath: "/x/node_modules/y/Spotify.app"), "Spotify")
        XCTAssertEqual(AppKey.name("Electron", bundleID: "com.github.Electron", bundlePath: "/Applications/Electron.app"), "Electron")
    }
}

final class ProtectionTests: XCTestCase {
    func group(_ id: String, kind: GroupKind = .app, path: String = "/Applications/X.app", hosted: [String] = [], pids: [Int32] = [1]) -> AppGroup {
        AppGroup(id: path, kind: kind, name: id, bundleID: id, bundlePath: path, mainPID: pids.first, pids: pids,
                 memoryBytes: 1 << 30, cpuPercent: 0, hostedCommands: hosted, hostedCPUPercent: 0)
    }
    func ctx(_ prefs: Preferences = Preferences(), front: String? = nil, work: ActiveWorkReason? = nil, cpu: Double = 0, idle: Double = 600) -> ProtectionContext {
        ProtectionContext(prefs: prefs, frontmostKey: front, selfBundleID: "com.amalmehta.RamClean", activeWork: work, cpuAverage: cpu, minutesSinceActive: idle)
    }

    func testIdleAppIsNotProtected() {
        XCTAssertNil(ProtectionRules.reason(for: group("com.spotify.client"), ctx()))
    }
    func testSpotifyPlayingIsProtected() {
        XCTAssertEqual(ProtectionRules.reason(for: group("com.spotify.client", pids: [5, 6]), ctx(work: .playingAudio)), .busy(.playingAudio))
    }
    func testTerminalRunningClaudeIsProtected() {
        XCTAssertEqual(ProtectionRules.reason(for: group("com.apple.Terminal", hosted: ["claude"]), ctx()), .hostsCommandLine(["claude"]))
    }
    func testBusyWorkToolIsProtectedButBusyNonWorkToolIsNot() {
        XCTAssertEqual(ProtectionRules.reason(for: group("com.apple.dt.Xcode"), ctx(cpu: 80)), .busyWork(cpu: 80))
        XCTAssertEqual(ProtectionRules.reason(for: group("com.jetbrains.pycharm"), ctx(cpu: 30)), .busyWork(cpu: 30))
        XCTAssertNil(ProtectionRules.reason(for: group("com.example.Game"), ctx(cpu: 80)))
    }
    func testSystemFrontmostRecentAndAlwaysKeep() {
        XCTAssertEqual(ProtectionRules.reason(for: group("com.apple.finder"), ctx()), .system)
        XCTAssertEqual(ProtectionRules.reason(for: group("x", path: "/System/Library/CoreServices/X.app"), ctx()), .system)
        XCTAssertEqual(ProtectionRules.reason(for: group("a"), ctx(front: "a")), .frontmost)
        XCTAssertEqual(ProtectionRules.reason(for: group("a"), ctx(idle: 5)), .recentlyUsed(minutes: 5))
        var fresh = ctx(idle: 5); fresh.everActive = false
        XCTAssertEqual(ProtectionRules.reason(for: group("a"), fresh), .learning(minutes: 5))
        var p = Preferences(); p.alwaysKeep = ["com.spotify.client"]
        XCTAssertEqual(ProtectionRules.reason(for: group("com.spotify.client"), ctx(p)), .alwaysKeep)
        XCTAssertEqual(ProtectionRules.reason(for: group("com.amalmehta.RamClean"), ctx()), .itself)
    }
    func testMenuBarAndCommandLineAreProtectedByDefault() {
        XCTAssertEqual(ProtectionRules.reason(for: group("m", kind: .menuBar), ctx()), .menuBarUtility)
        var p = Preferences(); p.includeMenuBarApps = true
        XCTAssertNil(ProtectionRules.reason(for: group("m", kind: .menuBar), ctx(p)))
        XCTAssertEqual(ProtectionRules.reason(for: group("c", kind: .commandLine), ctx()), .commandLine)
    }
}

final class HabitAndScoreTests: XCTestCase {
    var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testHabitStatsAndPersistence() {
        let now = Date()
        let store = HabitStore(directory: dir)
        store.creditForeground(key: "com.spotify.client", name: "Spotify", seconds: 1800, at: now)
        store.creditForeground(key: "com.spotify.client", name: "Spotify", seconds: 600, at: now.addingTimeInterval(-86_400 * 2))
        store.recordLaunch(key: "com.spotify.client", name: "Spotify", at: now)
        store.recordDecision(.kept, key: "com.spotify.client", name: "Spotify", at: now)
        store.save(now: now)

        let reloaded = HabitStore(directory: dir)
        let s = reloaded.stats(for: "com.spotify.client", now: now)
        XCTAssertEqual(s.foregroundMinutesToday, 30, accuracy: 0.01)
        XCTAssertEqual(s.avgDailyMinutes14d, 40.0 / 14, accuracy: 0.01)
        XCTAssertEqual(s.daysUsed14d, 2)
        XCTAssertEqual(s.launches7d, 1)
        XCTAssertEqual(s.timesKept, 1)
        XCTAssertEqual(reloaded.recentEvents.map(\.kind), [.launched, .kept])
        // Never seen in front: idle since RamClean started watching, not "forever".
        XCTAssertEqual(reloaded.stats(for: "never.seen", now: now.addingTimeInterval(3600)).minutesSinceActive, 60, accuracy: 1)
        XCTAssertFalse(reloaded.stats(for: "never.seen", now: now).everActive)
        XCTAssertTrue(s.everActive)
        let old = HabitStore(directory: dir.appendingPathComponent("old"), now: now.addingTimeInterval(-30 * 86_400))
        XCTAssertEqual(old.stats(for: "never.seen", now: now).minutesSinceActive, 20_160)
    }

    func f(idle: Double, avg: Double, days: Double, audio: Double = 0, kept: Double = 0, quit: Double = 0, id: String = "x") -> FeatureVector {
        FeatureVector(bundleID: id, memoryMB: 900, cpuPercent: 1, minutesSinceActive: idle, foregroundMinutesToday: 0,
                      avgDailyMinutes14d: avg, daysUsed14d: days, launches7d: 1, hourOfDay: 14, isWeekend: 0,
                      playingAudio: audio, timesKept: kept, timesQuit: quit)
    }

    func testHeuristicFavoursIdleRarelyUsedApps() {
        let deadweight = HeuristicScorer.score(f(idle: 600, avg: 1, days: 1))
        let habit = HeuristicScorer.score(f(idle: 600, avg: 90, days: 12))
        let fresh = HeuristicScorer.score(f(idle: 10, avg: 1, days: 1))
        XCTAssertGreaterThan(deadweight, 0.7)
        XCTAssertLessThan(habit, deadweight)
        XCTAssertLessThan(fresh, 0.3)
        XCTAssertLessThan(HeuristicScorer.score(f(idle: 600, avg: 1, days: 1, kept: 5)), 0.6)
    }

    func testModelStaysUntrainedUntilEnoughAnswersThenLearns() {
        let model = DeadweightModel(directory: dir)
        XCTAssertEqual(Trainer.train(model).isTrained, false)
        XCTAssertNil(model.probability(f(idle: 600, avg: 1, days: 1)))

        // You quit idle, rarely used apps and keep the ones you use daily.
        for i in 0..<15 {
            model.add(TrainingExample(date: Date(), features: f(idle: 300 + Double(i * 40), avg: Double(i % 3), days: 1, id: "dead\(i % 4)"), label: .deadweight, source: "test"))
            model.add(TrainingExample(date: Date(), features: f(idle: 200 + Double(i * 40), avg: 60 + Double(i), days: 10 + Double(i % 4), id: "keep\(i % 4)"), label: .keep, source: "test"))
        }
        let status = Trainer.train(model)
        XCTAssertTrue(status.isTrained, status.message)
        XCTAssertEqual(status.examples, 30)
        let pDead = model.probability(f(idle: 500, avg: 1, days: 1, id: "dead1"))!
        let pKeep = model.probability(f(idle: 500, avg: 70, days: 12, id: "keep1"))!
        XCTAssertGreaterThan(pDead, pKeep)
        // An app it has never seen still gets a model score, via the "_other" category.
        let unseen = model.score(f(idle: 500, avg: 1, days: 1, id: "brand.new.app"))
        XCTAssertTrue(unseen.usedModel)
        XCTAssertGreaterThan(unseen.value, 0.5)

        // The trained model is saved, so a launch with the same answers needn't retrain...
        let relaunched = DeadweightModel(directory: dir)
        XCTAssertTrue(relaunched.restoredFromDisk)
        XCTAssertTrue(relaunched.status.isTrained)
        XCTAssertEqual(relaunched.probability(f(idle: 500, avg: 1, days: 1, id: "dead1"))!, pDead, accuracy: 1e-9)

        // Persisted, and a regret flips the latest answer.
        let reopened = DeadweightModel(directory: dir)
        XCTAssertEqual(reopened.examples.count, 30)
        XCTAssertTrue(reopened.relabelLatest(key: "dead1", since: .distantPast, to: .keep))
        XCTAssertEqual(reopened.examples.last { $0.features.bundleID == "dead1" }?.label, .keep)

        // A quit that never happened takes its "deadweight" answer back, and that sticks.
        XCTAssertTrue(reopened.removeLatest(key: "dead2", since: .distantPast, label: .deadweight))
        XCTAssertFalse(reopened.removeLatest(key: "dead2", since: Date().addingTimeInterval(60), label: .deadweight), "nothing that recent")
        XCTAssertEqual(DeadweightModel(directory: dir).examples.count, 29)
        // ...but once the answers change, the saved model no longer matches and isn't used.
        XCTAssertFalse(DeadweightModel(directory: dir).restoredFromDisk)
    }

    /// RamClean trains through the RamClean Trainer helper, so Create ML never loads into the app.
    func testTrainingRunsInTheHelperAndTheAppLoadsItsModel() throws {
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("RamCleanTrainer")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: helper.path), "helper not built at \(helper.path)")
        let model = DeadweightModel(directory: dir)
        // Too few answers: the helper isn't started at all.
        model.add(TrainingExample(date: Date(), features: f(idle: 300, avg: 1, days: 1, id: "a"), label: .deadweight, source: "test"))
        XCTAssertFalse(model.train(helper: helper).isTrained)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.json").path))
        for i in 0..<10 {
            model.add(TrainingExample(date: Date(), features: f(idle: 300 + Double(i * 40), avg: 1, days: 1, id: "dead\(i % 3)"), label: .deadweight, source: "test"))
            model.add(TrainingExample(date: Date(), features: f(idle: 100, avg: 60 + Double(i), days: 10, id: "keep\(i % 3)"), label: .keep, source: "test"))
        }
        let status = model.train(helper: helper)
        XCTAssertTrue(status.isTrained, status.message)
        XCTAssertEqual(status.examples, 21)
        XCTAssertTrue(model.score(f(idle: 500, avg: 1, days: 1, id: "dead1")).usedModel)
        XCTAssertGreaterThan(model.probability(f(idle: 500, avg: 1, days: 1, id: "dead1"))!,
                             model.probability(f(idle: 100, avg: 70, days: 10, id: "keep1"))!)
        // No helper, or one that fails: a plain message, rules of thumb, nothing crashes.
        let broken = DeadweightModel(directory: dir)
        broken.add(TrainingExample(date: Date(), features: f(idle: 1, avg: 1, days: 1, id: "new"), label: .keep, source: "test"))
        let failed = broken.train(helper: URL(fileURLWithPath: "/usr/bin/false"))
        XCTAssertFalse(failed.isTrained)
        XCTAssertTrue(failed.message.hasPrefix("Training failed"), failed.message)
        XCTAssertFalse(broken.score(f(idle: 1, avg: 1, days: 1, id: "new")).usedModel)
        XCTAssertTrue(DeadweightModel(directory: dir).train(helper: nil).message.contains("missing"))
    }

    func testOnlyAppsThatCouldBeSuggestedAskTheModel() {
        func g(_ id: String, _ kind: GroupKind) -> AppGroup {
            AppGroup(id: "/Applications/\(id).app", kind: kind, name: id, bundleID: kind == .app ? id : nil, bundlePath: "/Applications/\(id).app",
                     mainPID: 1, pids: [1], memoryBytes: 1 << 30, cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
        }
        let idle = HabitStats(minutesSinceActive: 600, foregroundMinutesToday: 0, avgDailyMinutes14d: 0, daysUsed14d: 0,
                              launches7d: 0, timesKept: 0, timesQuit: 0, regrets: 0, everActive: true)
        var asked: [String] = []
        let result = Assessor(prefs: Preferences(), frontmostKey: "front", selfBundleID: nil, audioPIDs: [], cpuAverages: [:], now: Date())
            .assess([g("idle", .app), g("front", .app), g("helperd", .background)], stats: { _ in idle },
                    score: { asked.append($0.bundleID); return (0.9, true) })
        XCTAssertEqual(asked, ["idle"])
        XCTAssertEqual(result.map(\.usedModel), [true, false, false])
        XCTAssertEqual(result[0].verdict, .deadweight)
        XCTAssertEqual(result[1].verdict, .protected(.frontmost))
    }
}

final class PolicyTests: XCTestCase {
    func assessment(_ key: String, mb: Double, score: Double, verdict: Verdict = .deadweight, cpu: Double = 0) -> Assessment {
        let g = AppGroup(id: key, kind: .app, name: key, bundleID: key, bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: UInt64(mb * 1_048_576), cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: key, memoryMB: mb, cpuPercent: cpu, minutesSinceActive: 600, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 0, daysUsed14d: 0, launches7d: 0, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        return Assessment(group: g, features: f, score: score, usedModel: false, verdict: verdict, cpuAverage: cpu)
    }
    let tight = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 14 << 30)
    let roomy = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 6 << 30)

    func testPicksBiggestDeadweightOnlyWhenMemoryIsTight() {
        let policy = SuggestionPolicy(prefs: Preferences())
        let list = [assessment("small", mb: 200, score: 0.95), assessment("big", mb: 2000, score: 0.8),
                    assessment("kept", mb: 5000, score: 0.2, verdict: .keep)]
        XCTAssertEqual(policy.pick(from: list, system: tight, lastNotified: [:], lastAnyNotification: nil, now: Date())?.id, "big")
        XCTAssertNil(policy.pick(from: list, system: roomy, lastNotified: [:], lastAnyNotification: nil, now: Date()))
    }

    func testCooldownsAndCPUHogs() {
        let policy = SuggestionPolicy(prefs: Preferences())
        let now = Date()
        let list = [assessment("big", mb: 2000, score: 0.8)]
        XCTAssertNil(policy.pick(from: list, system: tight, lastNotified: ["big": now.addingTimeInterval(-600)], lastAnyNotification: nil, now: now))
        XCTAssertNil(policy.pick(from: list, system: tight, lastNotified: [:], lastAnyNotification: now.addingTimeInterval(-60), now: now))
        let hog = [assessment("hog", mb: 100, score: 0.9, cpu: 95)]
        XCTAssertEqual(policy.pick(from: hog, system: roomy, lastNotified: [:], lastAnyNotification: nil, now: now)?.id, "hog")
    }

    func testCPUHistoryAverages() {
        var h = CPUHistory(window: 3)
        func g(_ cpu: Double) -> AppGroup {
            AppGroup(id: "a", kind: .app, name: "a", bundleID: "a", bundlePath: nil, mainPID: 1, pids: [1], memoryBytes: 0, cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: 0)
        }
        _ = h.record([g(10)]); _ = h.record([g(20)]); _ = h.record([g(30)])
        XCTAssertEqual(h.record([g(90)])["a"]!, (20 + 30 + 90) / 3, accuracy: 0.001)
    }

    func testPreferencesDecodeKeepsDefaultsForMissingKeys() throws {
        let p = try JSONDecoder().decode(Preferences.self, from: Data(#"{"minAppMemoryMB": 999}"#.utf8))
        XCTAssertEqual(p.minAppMemoryMB, 999)
        XCTAssertEqual(p.memoryTriggerPercent, Preferences().memoryTriggerPercent)
    }
}

final class LiveSamplerTests: XCTestCase {
    func testSamplersReadThisMac() {
        let sampler = ProcessSampler()
        _ = sampler.sample()
        let procs = sampler.sample()
        XCTAssertGreaterThan(procs.count, 5)
        XCTAssertTrue(procs.contains { $0.pid == getpid() && $0.footprintBytes > 0 })

        let system = SystemSampler()
        _ = system.sample()
        let s = system.sample()
        XCTAssertGreaterThan(s.totalMemory, 0)
        XCTAssertGreaterThan(s.usedMemory, 0)
        XCTAssertGreaterThan(s.diskTotal, 0)
        _ = AudioActivity.pidsPlayingAudio() // must not crash
    }
}

final class RecommendationTests: XCTestCase {
    var home: URL!
    override func setUp() { home = FileManager.default.temporaryDirectory.appendingPathComponent("home-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    func write(_ rel: String, mb: Int) throws {
        let url = home.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: mb * 1_048_576).write(to: url)
    }

    /// Sets a file's (and folder's) modified and opened dates to `days` ago.
    func age(_ rel: String, days: Double) throws {
        var url = home.appendingPathComponent(rel)
        var rv = URLResourceValues()
        rv.contentModificationDate = Date().addingTimeInterval(-days * 86_400)
        rv.contentAccessDate = rv.contentModificationDate
        try url.setResourceValues(rv)
    }

    func scanner() -> DiskScanner {
        var sc = DiskScanner(home: home)
        sc.minCacheBytes = 2 * 1_048_576
        sc.minLibraryCacheBytes = 2 * 1_048_576
        sc.largeFileBytes = 3 * 1_048_576
        sc.minArtifactBytes = 2 * 1_048_576
        sc.oldDownloadBytes = 2 * 1_048_576
        sc.minAppBytes = 1
        sc.appFolders = [home.appendingPathComponent("Apps")]
        sc.appLastUsed = { _ in nil }
        sc.useSpotlight = false // temp folders aren't indexed; exercise the folder walk
        sc.toolPath = { "/fake/bin/\($0)" }
        sc.unavailableSimulators = { [] }
        return sc
    }

    func testDiskScanFindsCachesLargeFilesAndTrash() throws {
        try write("Library/Developer/Xcode/DerivedData/App-abc/Build/big.o", mb: 6)
        try write("Library/Developer/Xcode/Archives/2026/App.xcarchive/x", mb: 3)
        try write("Library/Developer/CoreSimulator/Devices/ABC/data/disk", mb: 3)
        try write("Library/Developer/CoreSimulator/Devices/LIVE/data/disk", mb: 3)
        try write("Library/Caches/Homebrew/downloads/x.tar.gz", mb: 3)
        try write("Library/pnpm/store/v3/files/ab", mb: 3)
        try write("Library/Caches/com.spotify.client/Data/blob", mb: 4)
        try write("Library/Caches/tiny/blob", mb: 1)
        try write(".cache/huggingface/model.bin", mb: 5)
        try write("Movies/trip.mov", mb: 5); try age("Movies/trip.mov", days: 200)
        try write("Movies/editing-now.mov", mb: 5)          // opened today: active work
        try write("Documents/notes.txt", mb: 1)
        try write("Library/Mail/huge.mbox", mb: 9)          // inside ~/Library: never a "large file"
        try write(".Trash/old.mov", mb: 2)

        var sc = scanner()
        sc.minArtifactBytes = 2 * 1_048_576
        sc.unavailableSimulators = { [self.home.appendingPathComponent("Library/Developer/CoreSimulator/Devices/ABC")] }
        let report = sc.scan()
        func item(_ name: String) -> DiskItem? { report.items.first { $0.name == name } }

        XCTAssertEqual(item("Xcode build data")?.kind, .cache)
        XCTAssertTrue(item("Xcode build data")!.canTrash)
        XCTAssertNotNil(item("Xcode build data")?.lastModified)
        XCTAssertNotNil(item("Xcode archives")?.caution)
        let sims = item("Unavailable simulators")
        XCTAssertEqual(sims?.canTrash, false)
        XCTAssertEqual(sims?.cleanupCommandText, "xcrun simctl delete unavailable")
        XCTAssertEqual(sims?.cleanupCommand?.first, "/fake/bin/xcrun")
        XCTAssertLessThan(sims?.bytes ?? 0, 6 * 1_048_576, "only the unavailable device is counted")
        XCTAssertEqual(item("Homebrew cache")?.cleanupCommandText, "brew cleanup --prune=all")
        XCTAssertEqual(item("Homebrew cache")?.canTrash, false)
        XCTAssertNil(item("Homebrew"), "not listed again as a plain app cache")
        XCTAssertEqual(item("pnpm store")?.canTrash, true)
        XCTAssertGreaterThan(report.commandBytes, 5 * 1_048_576)
        XCTAssertEqual(item("Spotify client cache")?.kind, .cache)
        XCTAssertNil(item("tiny"), "below the cache threshold")
        XCTAssertEqual(item("huggingface")?.kind, .cache)
        XCTAssertEqual(item("trip.mov")?.kind, .largeFile)
        XCTAssertEqual(item("trip.mov")?.suggestMove, true, "not opened in 200 days: move it off the Mac")
        XCTAssertNil(item("editing-now.mov"), "recently opened files are active work")
        XCTAssertNil(item("notes.txt"))
        XCTAssertNil(item("huge.mbox"))
        XCTAssertNil(item("big.o"), "files inside a listed cache aren't repeated")
        XCTAssertEqual(item("Trash")?.kind, .trash)
        XCTAssertEqual(item("Trash")?.canTrash, false)
        XCTAssertEqual(report.items.map { $0.bytes ?? 0 }, report.items.map { $0.bytes ?? 0 }.sorted(by: >))
        XCTAssertGreaterThan(report.reclaimableBytes, 18 * 1_048_576)
    }

    func testLibraryCachesNeedMoreSpaceAndBrewFallsBackToTrash() throws {
        try write("Library/Caches/com.example.mid/blob", mb: 3)
        try write("Library/Caches/Homebrew/downloads/x.tar.gz", mb: 3)
        var sc = scanner()
        sc.minLibraryCacheBytes = 5 * 1_048_576
        sc.toolPath = { _ in nil } // Homebrew not installed
        let report = sc.scan()
        XCTAssertNil(report.items.first { $0.name == "Example mid cache" }, "under the ~/Library/Caches threshold")
        let brew = report.items.first { $0.name == "Homebrew cache" }
        XCTAssertNil(brew?.cleanupCommand)
        XCTAssertEqual(brew?.canTrash, true)
    }

    func testStaleNodeModulesWalkSkipsLibraryHiddenAndDeepFolders() throws {
        func project(_ rel: String, days: Double) throws {
            try write("\(rel)/package.json", mb: 0)
            try write("\(rel)/node_modules/dep/index.js", mb: 3)
            for f in ["\(rel)/package.json", "\(rel)/node_modules/dep/index.js", "\(rel)/node_modules/dep", "\(rel)/node_modules", rel] {
                try age(f, days: days)
            }
        }
        try project("Work/2024/stale", days: 45)
        try project("Work/2024/recent", days: 10)
        try project("Library/Thing/stale", days: 45)
        try project(".hidden/stale", days: 45)
        try project("a/b/c/d/e/f/g/h/stale", days: 45)
        // A global npm install (no package.json beside it), not a project's dependencies.
        try write("sdk/node/lib/node_modules/npm/index.js", mb: 3)
        for f in ["sdk/node/lib/node_modules/npm/index.js", "sdk/node/lib/node_modules/npm", "sdk/node/lib/node_modules"] { try age(f, days: 45) }
        var sc = scanner()
        sc.maxNodeModulesDepth = 6
        let found = sc.staleNodeModules(isCancelled: { false })
        XCTAssertEqual(found.map(\.name), ["stale › node_modules"])
        XCTAssertTrue(found[0].path.hasSuffix("Work/2024/stale/node_modules"))
        XCTAssertNotNil(found[0].lastModified)
        XCTAssertTrue(found[0].canTrash)
        // Found once even though it's also a project the build-files step looks at.
        XCTAssertEqual(sc.scan().items.filter { $0.path == found[0].path }.count, 1)
    }

    func testStaleProjectsAppsAndDownloadsButNeverActiveWork() throws {
        // A project untouched for 60 days: its node_modules is fair game.
        try write("Code/old-site/package.json", mb: 0)
        try write("Code/old-site/node_modules/react/index.js", mb: 3)
        for f in ["Code/old-site/package.json", "Code/old-site/node_modules/react/index.js", "Code/old-site/node_modules/react",
                  "Code/old-site/node_modules"] { try age(f, days: 60) }
        // A project you're working on (fresh files): never suggested.
        try write("Code/live-app/Cargo.toml", mb: 0)
        try write("Code/live-app/target/debug/app", mb: 3)
        try age("Code/live-app/target/debug/app", days: 60); try age("Code/live-app/target", days: 60)
        // An old project whose build folder was just written to (a build running now): skipped.
        try write("Code/building/Package.swift", mb: 0); try age("Code/building/Package.swift", days: 90)
        try write("Code/building/.build/out.o", mb: 3)

        // Downloads: one old, one recent.
        try write("Downloads/Old Installer.dmg", mb: 4); try age("Downloads/Old Installer.dmg", days: 120)
        try write("Downloads/this-week.zip", mb: 4)

        // Apps: unused for 200 days, an Apple app, a protected one, a running one, one with no record.
        func app(_ name: String, _ id: String) throws {
            try write("Apps/\(name).app/Contents/MacOS/\(name)", mb: 1)
            let plist = ["CFBundleIdentifier": id, "CFBundleName": name, "CFBundlePackageType": "APPL", "CFBundleExecutable": name]
            try (plist as NSDictionary).write(to: home.appendingPathComponent("Apps/\(name).app/Contents/Info.plist"))
        }
        try app("OldGame", "com.example.oldgame")
        try app("Keynote Clone", "com.apple.fake")
        try app("Kept", "com.example.kept")
        try app("Running", "com.example.running")
        try app("Mystery", "com.example.mystery")

        var sc = scanner()
        sc.isKept = { $0 == "com.example.kept" }
        sc.runningAppPaths = [home.appendingPathComponent("Apps/Running.app").path]
        sc.appLastUsed = { $0.lastPathComponent == "Mystery.app" ? nil : Date().addingTimeInterval(-200 * 86_400) }
        let report = sc.scan()
        func item(_ name: String) -> DiskItem? { report.items.first { $0.name == name } }

        XCTAssertEqual(item("old-site › node_modules")?.kind, .buildArtifact)
        XCTAssertTrue(item("old-site › node_modules")!.reason.contains("npm install"))
        XCTAssertNil(item("live-app › target"), "active project")
        XCTAssertNil(item("building › .build"), "build folder written today")
        XCTAssertEqual(item("Old Installer.dmg")?.kind, .oldDownload)
        XCTAssertNil(item("this-week.zip"))
        XCTAssertEqual(report.items(.unusedApp).map(\.name), ["OldGame"])
        XCTAssertNotNil(item("OldGame")?.caution)

        // A background scan stays out of Desktop, Documents and Downloads (no permission prompts).
        try write("Documents/Code/old-docs-site/package.json", mb: 0)
        try write("Documents/Code/old-docs-site/node_modules/x/index.js", mb: 3)
        for f in ["Documents/Code/old-docs-site/package.json", "Documents/Code/old-docs-site/node_modules/x/index.js",
                  "Documents/Code/old-docs-site/node_modules/x", "Documents/Code/old-docs-site/node_modules"] { try age(f, days: 60) }
        sc.avoidProtectedFolders = true
        let quiet = sc.scan()
        XCTAssertNil(quiet.items.first { $0.name == "Old Installer.dmg" }, "Downloads not read")
        XCTAssertNil(quiet.items.first { $0.name == "old-docs-site › node_modules" }, "Documents not read")
        XCTAssertNotNil(quiet.items.first { $0.name == "old-site › node_modules" }, "other folders still scanned")
        sc.avoidProtectedFolders = false
        XCTAssertNotNil(sc.scan().items.first { $0.name == "old-docs-site › node_modules" })
    }

    /// The disk half of an automatic clean, end to end on a sample home folder: scan, pick,
    /// move to the Trash's stand-in, and leave active work, caches and big files alone.
    func testAutoCleanTrashesOnlyOldProjectsBuildFolders() throws {
        try write("Code/old-site/package.json", mb: 0)
        try write("Code/old-site/node_modules/react/index.js", mb: 3)
        for f in ["Code/old-site/package.json", "Code/old-site/node_modules/react/index.js", "Code/old-site/node_modules/react",
                  "Code/old-site/node_modules"] { try age(f, days: 60) }
        try write("Code/old-game/Cargo.toml", mb: 0)
        try write("Code/old-game/target/debug/game", mb: 4)
        for f in ["Code/old-game/Cargo.toml", "Code/old-game/target/debug/game", "Code/old-game/target/debug",
                  "Code/old-game/target"] { try age(f, days: 45) }
        try write("Code/live-app/Cargo.toml", mb: 0)                       // worked on today
        try write("Code/live-app/target/debug/app", mb: 3)
        try age("Code/live-app/target/debug/app", days: 60); try age("Code/live-app/target", days: 60)
        try write("Library/Developer/Xcode/DerivedData/App-abc/Build/big.o", mb: 6) // a cache: not auto-cleaned
        try write("Movies/holiday.mov", mb: 5); try age("Movies/holiday.mov", days: 200) // a large file: never

        let report = scanner().scan()
        var prefs = Preferences(); prefs.autoCleanEnabled = true
        let picked = AutoCleanPolicy(prefs: prefs).foldersToTrash(report, now: Date())
        XCTAssertEqual(Set(picked.map(\.name)), ["old-site › node_modules", "old-game › target"])

        // Moving them (the app uses the Trash; a folder stands in for it here) leaves the projects themselves.
        let bin = home.appendingPathComponent("FakeTrash")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (i, item) in picked.enumerated() {
            try FileManager.default.moveItem(atPath: item.path, toPath: bin.appendingPathComponent("\(i)").path)
        }
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Code/old-site/package.json").path))
        XCTAssertFalse(fm.fileExists(atPath: home.appendingPathComponent("Code/old-site/node_modules").path))
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Code/live-app/target/debug/app").path))
        XCTAssertTrue(fm.fileExists(atPath: home.appendingPathComponent("Movies/holiday.mov").path))
        // The next run finds nothing more to do.
        XCTAssertTrue(AutoCleanPolicy(prefs: prefs).foldersToTrash(scanner().scan(), now: Date()).isEmpty)
    }

    /// A package inside another git checkout with no git of its own (Emscripten's SDK keeps one at
    /// ~/emsdk/upstream/emscripten) is part of a tool, not an old project: listed with a caution,
    /// never ticked by Select All Safe or trashed by the automatic clean.
    func testPackagesInsideAnotherCheckoutAreNeverCleanedAutomatically() throws {
        func old(_ files: [String], days: Double = 45) throws { for f in files { try age(f, days: days) } }
        // The SDK: a git checkout that installed a package with its own node_modules.
        try write("emsdk/.git/HEAD", mb: 0)
        try write("emsdk/upstream/emscripten/package.json", mb: 0)
        try write("emsdk/upstream/emscripten/node_modules/acorn/index.js", mb: 3)
        try old(["emsdk/.git/HEAD", "emsdk/upstream/emscripten/package.json", "emsdk/upstream/emscripten/node_modules/acorn/index.js",
                 "emsdk/upstream/emscripten/node_modules/acorn", "emsdk/upstream/emscripten/node_modules"])
        // A Rust crate vendored inside another repo, with a build folder: same caution.
        try write("tools/.git/HEAD", mb: 0)
        try write("tools/vendor/crate/Cargo.toml", mb: 0)
        try write("tools/vendor/crate/target/debug/out", mb: 3)
        try old(["tools/.git/HEAD", "tools/vendor/crate/Cargo.toml", "tools/vendor/crate/target/debug/out",
                 "tools/vendor/crate/target/debug", "tools/vendor/crate/target"])
        // Your own old project with its own git, even inside another checkout (a submodule): no caution.
        try write("Code/.git/HEAD", mb: 0)
        try write("Code/old-site/.git/HEAD", mb: 0)
        try write("Code/old-site/package.json", mb: 0)
        try write("Code/old-site/node_modules/react/index.js", mb: 3)
        try old(["Code/.git/HEAD", "Code/old-site/.git/HEAD", "Code/old-site/.git", "Code/old-site/package.json", "Code/old-site/node_modules/react/index.js",
                 "Code/old-site/node_modules/react", "Code/old-site/node_modules"])
        // A repo at the home folder itself (dotfiles) doesn't make every project "nested".
        try write(".git/HEAD", mb: 0)
        try write("Sites/blog/package.json", mb: 0)
        try write("Sites/blog/node_modules/marked/index.js", mb: 3)
        try old(["Sites/blog/package.json", "Sites/blog/node_modules/marked/index.js", "Sites/blog/node_modules/marked", "Sites/blog/node_modules"])

        let report = scanner().scan()
        func item(_ name: String) -> DiskItem? { report.items.first { $0.name == name } }
        let sdk = try XCTUnwrap(item("emscripten › node_modules"), "still listed")
        XCTAssertTrue(sdk.caution?.contains("Part of ~/emsdk") ?? false, sdk.caution ?? "no caution")
        XCTAssertTrue(sdk.canTrash, "you can still move it yourself")
        XCTAssertTrue(item("crate › target")?.caution?.contains("Part of ~/tools") ?? false)
        XCTAssertNil(item("old-site › node_modules")?.caution)
        XCTAssertNil(item("blog › node_modules")?.caution)

        XCTAssertEqual(Set(report.safeToClear.filter { $0.kind == .buildArtifact }.map(\.name)), ["old-site › node_modules", "blog › node_modules"])
        var prefs = Preferences(); prefs.autoCleanEnabled = true
        XCTAssertEqual(Set(AutoCleanPolicy(prefs: prefs).foldersToTrash(report, now: Date()).map(\.name)),
                       ["old-site › node_modules", "blog › node_modules"])
    }

    func testBulkSizingMatchesFtsAndSizeCacheReuse() throws {
        for i in 0..<5 { try write("tree/a\(i)/b/c/file\(i).bin", mb: 1) }
        try write("tree/top.bin", mb: 2)
        let tree = home.appendingPathComponent("tree")
        XCTAssertEqual(DiskScanner.allocatedSize(tree), DiskScanner.ftsSize(tree.path))
        XCTAssertGreaterThanOrEqual(DiskScanner.allocatedSize(tree), 7 * 1_048_576)
        XCTAssertEqual(DiskScanner.allocatedSize(home.appendingPathComponent("tree/top.bin")), DiskScanner.ftsSize(tree.path + "/top.bin"))

        let cache = SizeCache()
        var measured = 0
        func size() -> Int64 { cache.size(of: tree, now: Date(), measure: { measured += 1; return DiskScanner.allocatedSize($0) }) }
        let first = size()
        XCTAssertEqual(size(), first)
        XCTAssertEqual(measured, 1, "unchanged folder: remembered size reused")
        try write("tree/new.bin", mb: 1) // changes the folder's own modification time
        XCTAssertGreaterThan(size(), first)
        XCTAssertEqual(measured, 2, "folder changed: measured again")
        cache.reuse = false
        _ = size()
        XCTAssertEqual(measured, 3, "Rescan measures fresh")

        // Saved and reloaded (an app relaunch): still reused.
        cache.reuse = true
        let file = home.appendingPathComponent("sizes.json")
        cache.save(to: file)
        let reloaded = SizeCache(contentsOf: file)
        XCTAssertEqual(reloaded.count, 1)
        _ = reloaded.size(of: tree, now: Date(), measure: { _ in measured += 1; return 0 })
        XCTAssertEqual(measured, 3, "reloaded size reused after relaunch")
        XCTAssertEqual(reloaded.lastKnownSize(tree.path), DiskScanner.allocatedSize(tree))
    }

    func testManyTreesSizedTogetherMatchFtsAndReportEachOnce() throws {
        for i in 0..<4 { try write("t\(i)/x/y/f.bin", mb: i + 1); try write("t\(i)/g.bin", mb: 1) }
        try write("single.bin", mb: 2)
        let paths = (0..<4).map { home.appendingPathComponent("t\($0)").path } + [home.appendingPathComponent("single.bin").path, home.appendingPathComponent("missing").path]
        let lock = NSLock()
        var reported: [Int: Int64] = [:], calls = 0
        let sizes = DiskScanner.allocatedSizes(paths, onEach: { i, size in lock.lock(); reported[i] = size; calls += 1; lock.unlock() })
        XCTAssertEqual(sizes, paths.map(DiskScanner.ftsSize))
        XCTAssertEqual(calls, paths.count, "each tree reported once, when it's done")
        XCTAssertEqual(paths.indices.map { reported[$0] }, sizes)
        XCTAssertEqual(sizes.last, 0)
    }

    func testHomeWalkFindsLargeFilesProjectsAndNodeModules() throws {
        try write("Movies/big.mov", mb: 4)
        try write("Code/app/package.json", mb: 0)
        try write("Code/app/node_modules/dep/index.js", mb: 1)
        try write("Code/app/node_modules/dep/package.json", mb: 0) // inside build output: not a project
        try write("Code/app/dist/huge.bin", mb: 4)                 // inside build output: not a large file
        try write(".hidden/big.bin", mb: 4)
        try write(".hidden/proj/Cargo.toml", mb: 0)
        try write("Library/big.bin", mb: 4)
        try write("Documents/notes/big.bin", mb: 4)
        try write("Documents/site/package.json", mb: 0)
        var sc = scanner()
        let real = DiskScanner.realPath(home.path)
        var index = sc.walkIndex(isCancelled: { false })
        XCTAssertEqual(Set(index.big.map(\.path)), [real + "/Movies/big.mov", real + "/Documents/notes/big.bin"])
        XCTAssertNotNil(index.big.first?.opened)
        XCTAssertEqual(Set(index.markers), [real + "/Code/app/package.json", real + "/Documents/site/package.json"])
        XCTAssertEqual(index.nodeModules, [real + "/Code/app/node_modules"])

        sc.avoidProtectedFolders = true
        index = sc.walkIndex(isCancelled: { false })
        XCTAssertEqual(index.big.map(\.path), [real + "/Movies/big.mov"], "Documents not read")
        XCTAssertEqual(index.markers, [real + "/Code/app/package.json"])

        sc.maxNodeModulesDepth = 2
        XCTAssertEqual(sc.walkIndex(isCancelled: { false }).nodeModules, [], "deeper than the limit")
        XCTAssertTrue(sc.walkIndex(isCancelled: { true }).big.isEmpty, "stops when cancelled")
    }

    func testRefreshReusesTheLastHomeWalkAndRechecksIt() throws {
        try write("Movies/big.mov", mb: 4)
        try write("Movies/gone.mov", mb: 4)
        try write("Code/app/package.json", mb: 0)
        try write("Documents/doc.mov", mb: 4)
        let real = DiskScanner.realPath(home.path)
        var sc = scanner()
        sc.scanMemory = ScanMemory()
        XCTAssertEqual(sc.homeIndex(isCancelled: { false }).big.count, 3)

        // Changes after the walk: one file removed, one grown, one new file and one new project.
        try FileManager.default.removeItem(at: home.appendingPathComponent("Movies/gone.mov"))
        try write("Movies/big.mov", mb: 6)
        try write("Movies/new.mov", mb: 4)
        try write("Code/new/Cargo.toml", mb: 0)
        let reused = sc.homeIndex(isCancelled: { false })
        XCTAssertEqual(Set(reused.big.map(\.path)), [real + "/Movies/big.mov", real + "/Documents/doc.mov"], "removed file dropped; new one waits")
        XCTAssertGreaterThanOrEqual(reused.big.first { $0.path.hasSuffix("big.mov") }?.size ?? 0, 6 * 1_048_576, "current size")
        XCTAssertEqual(reused.markers, [real + "/Code/app/package.json"])

        // A walk that read Documents serves a scan that stays out of them…
        sc.avoidProtectedFolders = true
        XCTAssertEqual(sc.homeIndex(isCancelled: { false }).markers, [real + "/Code/app/package.json"])
        // …but a walk that skipped them doesn't serve one that reads them.
        var quiet = scanner()
        quiet.avoidProtectedFolders = true
        quiet.scanMemory = ScanMemory()
        _ = quiet.homeIndex(isCancelled: { false })
        quiet.avoidProtectedFolders = false
        XCTAssertTrue(quiet.homeIndex(isCancelled: { false }).big.contains { $0.path.hasSuffix("doc.mov") })

        // Saved and reloaded (an app relaunch): still reused.
        sc.avoidProtectedFolders = false
        let file = home.appendingPathComponent("walk.json")
        sc.scanMemory!.save(to: file)
        sc.scanMemory = ScanMemory(contentsOf: file)
        XCTAssertFalse(sc.homeIndex(isCancelled: { false }).big.contains { $0.path.hasSuffix("new.mov") })

        // Too old, or Rescan: walked again, so the new file and project show up.
        sc.scanMemory!.reuse = false
        let fresh = sc.homeIndex(isCancelled: { false })
        XCTAssertTrue(fresh.big.contains { $0.path.hasSuffix("new.mov") })
        XCTAssertEqual(Set(fresh.markers), [real + "/Code/app/package.json", real + "/Code/new/Cargo.toml"])
        sc.scanMemory!.reuse = true
        try write("Movies/newer.mov", mb: 4)
        sc.now = Date().addingTimeInterval(7 * 3600)
        XCTAssertTrue(sc.homeIndex(isCancelled: { false }).big.contains { $0.path.hasSuffix("newer.mov") }, "older than maxAge")
    }

    func testOverviewAndTrashRowFollowMovesToTheTrash() {
        let mb: Int64 = 1 << 20
        var report = DiskReport(items: [
            DiskItem(name: "npm cache", path: "/a", bytes: 5 * mb, kind: .cache, reason: ""),
            DiskItem(name: "site › node_modules", path: "/b", bytes: 3 * mb, kind: .buildArtifact, reason: ""),
            DiskItem(name: "Xcode archives", path: "/c", bytes: 9 * mb, kind: .cache, reason: "", caution: "Check"),
        ], scannedAt: Date())
        let o = report.overview
        XCTAssertEqual(o.winBytes, 17 * mb)
        XCTAssertEqual(o.byKind[.cache]?.map(\.path), ["/a", "/c"])
        XCTAssertEqual(o.byPath["/b"]?.name, "site › node_modules")
        XCTAssertEqual(o.safeBytes, 8 * mb)
        XCTAssertEqual(o.biggestWins.first?.path, "/c")

        // No Trash row yet: moving 5 MB there adds one.
        report.items.removeAll { $0.path == "/a" }
        report.trashChanged(by: 5 * mb, trashPath: "/t")
        XCTAssertEqual(report.items(.trash).first?.bytes, 5 * mb)
        report.trashChanged(by: 3 * mb, trashPath: "/t")
        XCTAssertEqual(report.items(.trash).first?.bytes, 8 * mb)
        XCTAssertEqual(report.items.map { $0.bytes ?? 0 }, report.items.map { $0.bytes ?? 0 }.sorted(by: >), "still biggest first")
        // Undo takes it back out; an emptied Trash row goes away.
        report.trashChanged(by: -8 * mb, trashPath: "/t")
        XCTAssertTrue(report.items(.trash).isEmpty)
        // A Trash macOS wouldn't let RamClean measure stays unmeasured.
        report.items.append(DiskItem(name: "Trash", path: "/t", bytes: nil, kind: .trash, reason: "", canTrash: false))
        report.trashChanged(by: 2 * mb, trashPath: "/t")
        XCTAssertNil(report.items(.trash).first?.bytes)
    }

    func testSimulatorListIsRememberedUntilADeviceChanges() throws {
        try write("Library/Developer/CoreSimulator/Devices/OLD/data/disk", mb: 3)
        var asked = 0
        var sc = scanner()
        sc.minArtifactBytes = 1 * 1_048_576
        sc.scanMemory = ScanMemory()
        sc.unavailableSimulators = { asked += 1; return [self.home.appendingPathComponent("Library/Developer/CoreSimulator/Devices/OLD")] }
        XCTAssertNotNil(sc.unavailableSimulatorItem(isCancelled: { false }))
        XCTAssertNotNil(sc.unavailableSimulatorItem(isCancelled: { false }))
        XCTAssertEqual(asked, 1, "simctl asked once")
        // A device added (the Devices folder changes): asked again.
        try write("Library/Developer/CoreSimulator/Devices/NEW/data/disk", mb: 1)
        _ = sc.unavailableSimulatorItem(isCancelled: { false })
        XCTAssertEqual(asked, 2)
        // Rescan asks again too; a device deleted since is left out without asking.
        sc.scanMemory!.reuse = false
        _ = sc.unavailableSimulatorItem(isCancelled: { false })
        XCTAssertEqual(asked, 3)
        sc.scanMemory!.reuse = true
        try FileManager.default.removeItem(at: home.appendingPathComponent("Library/Developer/CoreSimulator/Devices/OLD/data"))
        try FileManager.default.removeItem(at: home.appendingPathComponent("Library/Developer/CoreSimulator/Devices/OLD"))
        // Removing OLD changes the Devices folder, so this asks; the answer still names OLD, which is filtered out.
        XCTAssertNil(sc.unavailableSimulatorItem(isCancelled: { false }))
    }

    func testSafeToClearIsOnlyRebuildableItemsWithNothingToCheck() {
        let mb: Int64 = 1 << 20
        let report = DiskReport(items: [
            DiskItem(name: "npm cache", path: "/a", bytes: 5 * mb, kind: .cache, reason: ""),
            DiskItem(name: "site › node_modules", path: "/b", bytes: 3 * mb, kind: .buildArtifact, reason: ""),
            DiskItem(name: "Xcode archives", path: "/c", bytes: 9 * mb, kind: .cache, reason: "", caution: "Keep any you may need"),
            DiskItem(name: "Homebrew cache", path: "/d", bytes: 4 * mb, kind: .cache, reason: "", canTrash: false, cleanupCommand: ["/b/brew", "cleanup"]),
            DiskItem(name: "trip.mov", path: "/e", bytes: 8 * mb, kind: .largeFile, reason: ""),
            DiskItem(name: "Old app", path: "/f", bytes: 2 * mb, kind: .unusedApp, reason: ""),
            DiskItem(name: "unmeasured", path: "/g", bytes: nil, kind: .cache, reason: ""),
        ], scannedAt: Date())
        XCTAssertEqual(report.safeToClear.map(\.path), ["/a", "/b"])
    }

    func testSummaryTotalsAndBiggestWins() {
        let gb: Int64 = 1 << 30
        let r = DiskReport(items: [
            DiskItem(name: "uv", path: "/c/uv", bytes: 5 * gb, kind: .cache, reason: ""),
            DiskItem(name: "Docker disk image", path: "/c/sim", bytes: 7 * gb, kind: .cache, reason: "", canTrash: false),
            DiskItem(name: "npm", path: "/c/npm", bytes: 1 * gb, kind: .cache, reason: ""),
            DiskItem(name: "site › node_modules", path: "/p/nm", bytes: 2 * gb, kind: .buildArtifact, reason: ""),
            DiskItem(name: "trip.mov", path: "/m/trip.mov", bytes: 12 * gb, kind: .largeFile, reason: "", suggestMove: true),
            DiskItem(name: "current.mov", path: "/m/cur.mov", bytes: 20 * gb, kind: .largeFile, reason: ""),   // not stale: not a win
            DiskItem(name: "Trash", path: "/t", bytes: 3 * gb, kind: .trash, reason: "", canTrash: false),
        ], scannedAt: Date())
        XCTAssertEqual(r.totals.map(\.kind), [.largeFile, .cache, .trash, .buildArtifact])
        XCTAssertEqual(r.totals.first { $0.kind == .cache }?.bytes, 6 * gb, "only trashable caches count")
        XCTAssertEqual(r.biggestWins().map(\.name), ["trip.mov", "uv", "Trash"])
    }

    func testPrettyNamesAndDurations() {
        XCTAssertEqual(DiskScanner.prettyCacheName("com.spotify.client"), "Spotify client cache")
        XCTAssertEqual(DiskScanner.prettyCacheName("Homebrew"), "Homebrew")
        XCTAssertEqual(HumanFormat.duration(minutes: 0.5), "under a minute")
        XCTAssertEqual(HumanFormat.duration(minutes: 90), "1.5 h")
        XCTAssertEqual(HumanFormat.duration(minutes: 1440 * 5), "5 days")
        XCTAssertEqual(HumanFormat.duration(minutes: 1440 * 120), "4 months")
    }

    func testAppReasons() {
        let g = AppGroup(id: "s", kind: .app, name: "Spotify", bundleID: "s", bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: 1 << 30, cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: "s", memoryMB: 1024, cpuPercent: 12, minutesSinceActive: 180, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 0.2, daysUsed14d: 1, launches7d: 0, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 2)
        let a = Assessment(group: g, features: f, score: 0.9, usedModel: false, verdict: .deadweight, cpuAverage: 12)
        XCTAssertEqual(a.reasons, ["Idle 3 h", "Rarely used (1 of 14 days)", "12% CPU", "You quit it 2× before"])
        var p = a; p.verdict = .protected(.busy(.playingAudio))
        XCTAssertEqual(p.reasons.first, "Playing audio")
        var r = a; r.verdict = .protected(.recentlyUsed(minutes: 16))
        XCTAssertEqual(r.reasons, ["Used 16 min ago", "Rarely used (1 of 14 days)", "12% CPU", "You quit it 2× before"])
    }

    func reasonAssessment(idle: Double, mb: UInt64, daysUsed7d: Int = 0, answers: [HabitAnswer] = [], everActive: Bool = true,
                          cpu: Double = 0) -> Assessment {
        let g = AppGroup(id: "s", kind: .app, name: "Spotify", bundleID: "s", bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: mb << 20, cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: "s", memoryMB: Double(mb), cpuPercent: cpu, minutesSinceActive: idle, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 0, daysUsed14d: Double(daysUsed7d), launches7d: 0, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        return Assessment(group: g, features: f, score: 0.9, usedModel: false, verdict: .deadweight, cpuAverage: cpu,
                          everActive: everActive, daysUsed7d: daysUsed7d, recentAnswers: answers)
    }

    func testQuitReasonLongIdle() {
        let a = reasonAssessment(idle: 3 * 1440, mb: 2150, answers: [.kept, .quit, .quit, .quit, .quit])
        XCTAssertEqual(QuitReason.text(for: a), "Idle 3 days, \(HumanFormat.bytes(2150 << 20)), you quit it the last 4 times, barely used this week.")
        // Idle over a week: the week's use goes without saying.
        let b = reasonAssessment(idle: 9 * 1440, mb: 800, answers: [.quit])
        XCTAssertEqual(QuitReason.text(for: b), "Idle 9 days, \(HumanFormat.bytes(800 << 20)), you quit it last time.")
    }

    func testQuitReasonUsedOften() {
        let a = reasonAssessment(idle: 150, mb: 1400, daysUsed7d: 6, answers: [.quit, .kept])
        XCTAssertEqual(QuitReason.text(for: a), "Idle 2.5 h, \(HumanFormat.bytes(1400 << 20)), you kept it last time, used 6 of the last 7 days.")
        let daily = reasonAssessment(idle: 45, mb: 600, daysUsed7d: 7)
        XCTAssertEqual(QuitReason.text(for: daily), "Idle 45 min, \(HumanFormat.bytes(600 << 20)), used every day this week.")
    }

    func testQuitReasonNoHistory() {
        let a = reasonAssessment(idle: 200, mb: 900, everActive: false)
        XCTAssertEqual(QuitReason.text(for: a), "Not used since RamClean started, \(HumanFormat.bytes(900 << 20)), no history yet.")
    }

    func testQuitReasonGrowthAndLength() {
        let now = Date()
        let a = reasonAssessment(idle: 300, mb: 3000, daysUsed7d: 3, answers: [.quit, .quit, .quit], cpu: 22)
        let growth = MemoryGrowth.Growth(from: 1000 << 20, to: 3000 << 20, since: now.addingTimeInterval(-3 * 3600))
        let text = QuitReason.text(for: a, growth: growth, now: now)
        XCTAssertTrue(text.hasPrefix("Idle 5 h, \(HumanFormat.bytes(3000 << 20)) (up \(HumanFormat.bytes(2000 << 20)) in 3 h), 22% CPU"), text)
        XCTAssertLessThanOrEqual(text.count, QuitReason.maxLength, "fits two notification lines")
        XCTAssertFalse(text.contains("of the last 7 days"), "the week's use is dropped first when it's too long")
    }

    func testAnswersAreRemembered() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HabitStore(directory: dir)
        let now = Date()
        store.recordDecision(.kept, key: "k", name: "K", at: now)
        store.recordDecision(.quitBySuggestion, key: "k", name: "K", at: now)
        store.recordDecision(.quitBySuggestion, key: "k", name: "K", at: now)
        store.recordDecision(.regretRelaunch, key: "k", name: "K", at: now) // the last quit becomes a keep
        XCTAssertEqual(store.stats(for: "k", now: now).recentAnswers, [.kept, .quit, .kept])
        store.save(now: now)
        XCTAssertEqual(HabitStore(directory: dir).stats(for: "k", now: now).recentAnswers, [.kept, .quit, .kept])
    }
}

final class AlertTests: XCTestCase {
    func snap(mem: Double = 0.5, cpu: Double = 10, diskUsed: Double = 0.5, pressure: MemoryPressure = .normal) -> SystemSnapshot {
        SystemSnapshot(totalMemory: 32 << 30, usedMemory: UInt64(mem * Double(32 << 30)), pressure: pressure, cpuPercent: cpu,
                       diskTotal: 1_000_000_000_000, diskFree: Int64((1 - diskUsed) * 1_000_000_000_000))
    }

    func testThresholdsSustainRepeatRecoverAndSnooze() {
        var m = ThresholdMonitor(prefs: Preferences())
        let t0 = Date()
        XCTAssertEqual(m.update(snap(mem: 0.9, pressure: .warning), now: t0), [.memory])
        XCTAssertEqual(m.update(snap(mem: 0.9, pressure: .warning), now: t0.addingTimeInterval(600)), [], "no repeat within an hour")
        XCTAssertEqual(m.update(snap(mem: 0.9, pressure: .warning), now: t0.addingTimeInterval(3700)), [.memory], "repeats hourly while over")
        _ = m.update(snap(mem: 0.5), now: t0.addingTimeInterval(3800)) // recovered
        XCTAssertEqual(m.update(snap(mem: 0.9, pressure: .warning), now: t0.addingTimeInterval(3900)), [.memory], "re-armed after recovery")

        // CPU must stay over 97% for 2 minutes.
        XCTAssertEqual(m.update(snap(cpu: 99), now: t0), [])
        XCTAssertEqual(m.update(snap(cpu: 99), now: t0.addingTimeInterval(60)), [])
        XCTAssertEqual(m.update(snap(cpu: 99), now: t0.addingTimeInterval(125)), [.cpu])
        _ = m.update(snap(cpu: 50), now: t0.addingTimeInterval(130))
        XCTAssertEqual(m.update(snap(cpu: 99), now: t0.addingTimeInterval(135)), [], "spike after a dip starts the clock again")

        // Disk at 99%+ used; snoozing silences it.
        var d = ThresholdMonitor(prefs: Preferences())
        d.snooze(.disk, until: t0.addingTimeInterval(3600))
        XCTAssertEqual(d.update(snap(diskUsed: 0.995), now: t0), [])
        XCTAssertEqual(d.update(snap(diskUsed: 0.995), now: t0.addingTimeInterval(3601)), [.disk])

        var off = Preferences(); off.alertsEnabled = false
        var o = ThresholdMonitor(prefs: off)
        XCTAssertEqual(o.update(snap(mem: 0.99, cpu: 100, diskUsed: 1), now: t0), [])
    }

    func assessment(_ name: String, mb: Double, cpu: Double = 0, idle: Double = 300, verdict: Verdict = .deadweight) -> Assessment {
        let g = AppGroup(id: name, kind: .app, name: name, bundleID: name, bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: UInt64(mb * 1_048_576), cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: name, memoryMB: mb, cpuPercent: cpu, minutesSinceActive: idle, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 0, daysUsed14d: 1, launches7d: 0, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        return Assessment(group: g, features: f, score: 0.9, usedModel: false, verdict: verdict, cpuAverage: cpu)
    }

    func testRecommendationsInAlerts() {
        let list = [assessment("Claude", mb: 4000, cpu: 60, verdict: .protected(.frontmost)),
                    assessment("Spotify", mb: 400), assessment("Acrobat", mb: 480, verdict: .keep),
                    assessment("Game", mb: 300, cpu: 80, verdict: .keep)]
        let m = AlertRecommender.memory(snap(mem: 0.88), list)
        XCTAssertEqual(m.title, "Memory is 88% full")
        XCTAssertTrue(m.body.contains("Quit Spotify"), m.body)          // deadweight first, even if smaller
        XCTAssertFalse(m.body.contains("Claude ("), "protected apps aren't recommended")
        XCTAssertEqual(m.action, AlertAction(kind: .quit, target: "Spotify", label: "Quit Spotify"))

        let c = AlertRecommender.cpu(snap(cpu: 99), list)
        XCTAssertEqual(c.action?.label, "Quit Game")

        let busyOnly = AlertRecommender.cpu(snap(cpu: 99), [list[0]])
        XCTAssertNil(busyOnly.action)
        XCTAssertTrue(busyOnly.body.contains("Busiest: Claude"), busyOnly.body)

        let report = DiskReport(items: [
            DiskItem(name: "uv", path: "/c/uv", bytes: 5 << 30, kind: .cache, reason: ""),
            DiskItem(name: "old-site › node_modules", path: "/p/nm", bytes: 2 << 30, kind: .buildArtifact, reason: ""),
            DiskItem(name: "OldGame", path: "/A/OldGame.app", bytes: 1 << 30, kind: .unusedApp, reason: ""),
            DiskItem(name: "trip.mov", path: "/m/trip.mov", bytes: 12 << 30, kind: .largeFile, reason: "", suggestMove: true),
        ], scannedAt: Date())
        let d = AlertRecommender.disk(snap(diskUsed: 0.995), report)
        XCTAssertEqual(d.title, "Disk is 100% full")
        XCTAssertTrue(d.body.contains("Clear uv"), d.body)
        XCTAssertTrue(d.body.contains("old-site › node_modules"), d.body)
        XCTAssertTrue(d.body.contains("uninstall OldGame"), d.body)
        XCTAssertTrue(d.body.contains("move trip.mov"), d.body)
        XCTAssertEqual(d.action, AlertAction(kind: .trash, target: "/c/uv", label: "Trash uv"))
        XCTAssertNil(AlertRecommender.disk(snap(diskUsed: 0.995), nil).action)
    }
}

final class KillLabelTests: XCTestCase {
    var dir: URL!
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func kill(_ key: String = "com.spotify.client", terminatedAfter: TimeInterval? = 5) -> KillRecord {
        var r = KillRecord(key: key, name: "Spotify", killedAt: t0, source: "notification", memoryBytes: 1 << 30)
        r.terminatedAt = terminatedAfter.map { t0.addingTimeInterval($0) }
        return r
    }
    func at(minutes m: Double) -> Date { t0.addingTimeInterval(m * 60) }

    func testQuickRelaunchIsANegativeLabel() {
        XCTAssertEqual(KillLabeler.outcome(kill(), relaunchedAt: at(minutes: 3), now: at(minutes: 3)), .relaunched)
        XCTAssertEqual(KillLabeler.outcome(kill(), relaunchedAt: at(minutes: 29.9), now: at(minutes: 29.9)), .relaunched)
        XCTAssertEqual(KillLabeler.label(for: .relaunched), .keep)
    }

    func testStayingClosedForThirtyMinutesConfirmsDeadweight() {
        XCTAssertNil(KillLabeler.outcome(kill(), relaunchedAt: nil, now: at(minutes: 29)), "still inside the window")
        XCTAssertEqual(KillLabeler.outcome(kill(), relaunchedAt: nil, now: at(minutes: 30)), .stayedClosed)
        // Reopening after the window is not a regret.
        XCTAssertEqual(KillLabeler.outcome(kill(), relaunchedAt: at(minutes: 30), now: at(minutes: 30)), .stayedClosed)
        XCTAssertEqual(KillLabeler.label(for: .stayedClosed), .deadweight)
    }

    func testAnAppThatNeverQuitTeachesNothing() {
        let stuck = kill(terminatedAfter: nil)
        XCTAssertNil(KillLabeler.outcome(stuck, relaunchedAt: at(minutes: 2), now: at(minutes: 2)), "can't relaunch what never quit")
        XCTAssertEqual(KillLabeler.outcome(stuck, relaunchedAt: nil, now: at(minutes: 31)), .neverQuit)
        XCTAssertNil(KillLabeler.label(for: .neverQuit))
    }

    func testLedgerResolvesRelaunchesAndExpiriesAndSurvivesRestart() {
        let ledger = KillLedger(directory: dir)
        ledger.recordKill(KillRecord(key: "a", name: "A", killedAt: t0, source: "window"))
        ledger.recordKill(KillRecord(key: "b", name: "B", killedAt: t0, source: "window"))
        ledger.recordKill(KillRecord(key: "c", name: "C", killedAt: t0, source: "window"))
        XCTAssertNotNil(ledger.noteTerminated(key: "a", at: at(minutes: 0.1)))
        XCTAssertNil(ledger.noteTerminated(key: "a", at: at(minutes: 0.2)), "announced once")
        ledger.markForced(key: "b")
        XCTAssertNotNil(ledger.noteTerminated(key: "b", at: at(minutes: 0.3)))
        XCTAssertNil(ledger.noteLaunch(key: "other", at: at(minutes: 1)))

        // RamClean restarts; the kills are still being followed.
        let reloaded = KillLedger(directory: dir)
        XCTAssertEqual(reloaded.pending.map(\.key), ["a", "b", "c"])
        XCTAssertTrue(reloaded.pending[1].forced)

        let hit = reloaded.noteLaunch(key: "a", at: at(minutes: 10))
        XCTAssertEqual(hit?.record.key, "a")
        XCTAssertEqual(hit?.outcome, .relaunched)
        XCTAssertNil(reloaded.noteLaunch(key: "a", at: at(minutes: 11)), "a second launch isn't a second regret")
        XCTAssertTrue(reloaded.expire(now: at(minutes: 20)).isEmpty)

        let done = reloaded.expire(now: at(minutes: 30))
        XCTAssertEqual(done.map(\.record.key), ["b", "c"])
        XCTAssertEqual(done.map(\.outcome), [.stayedClosed, .neverQuit])
        XCTAssertTrue(KillLedger(directory: dir).pending.isEmpty)
    }

    func testANewerKillOfTheSameAppRestartsTheWindow() {
        let ledger = KillLedger(directory: dir)
        ledger.recordKill(KillRecord(key: "a", name: "A", killedAt: t0, source: "window"))
        ledger.recordKill(KillRecord(key: "a", name: "A", killedAt: at(minutes: 25), source: "window"))
        ledger.noteTerminated(key: "a", at: at(minutes: 25.1))
        XCTAssertEqual(ledger.pending.count, 1)
        XCTAssertEqual(ledger.noteLaunch(key: "a", at: at(minutes: 50))?.outcome, .relaunched)
    }
}

final class StaleDiskReportTests: XCTestCase {
    func testDroppingMissingKeepsOnlyItemsStillOnDisk() {
        let report = DiskReport(items: [
            DiskItem(name: "uv", path: "/Users/me/.cache/uv", bytes: 5 << 30, kind: .cache, reason: ""),
            DiskItem(name: "old.zip", path: "/Users/me/Downloads/old.zip", bytes: 1 << 30, kind: .oldDownload, reason: ""),
        ], scannedAt: Date(timeIntervalSince1970: 0))
        let left = report.droppingMissing { $0 != "/Users/me/.cache/uv" }
        XCTAssertEqual(left.items.map(\.name), ["old.zip"])
        XCTAssertEqual(left.scannedAt, report.scannedAt)
    }
}

final class ForecastTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let gb: Int64 = 1 << 30

    func testForecastNeedsHalfADayOfHistory() {
        var h = DiskHistory()
        XCTAssertTrue(h.record(free: 50 * gb, at: t0))
        XCTAssertFalse(h.record(free: 49 * gb, at: t0.addingTimeInterval(600)), "one sample per 30 minutes")
        h.record(free: 48 * gb, at: t0.addingTimeInterval(6 * 3600))
        XCTAssertNil(h.daysUntil(free: 10 * gb, now: t0.addingTimeInterval(6 * 3600)))
    }

    func testSteadyLossPredictsWhenTheDiskFills() {
        var h = DiskHistory()
        // Losing 4 GB a day for two days: 42 GB free, 10 GB floor → 8 days.
        for hour in stride(from: 0, through: 48, by: 1) {
            h.record(free: 50 * gb - Int64(Double(4 * gb) * Double(hour) / 24), at: t0.addingTimeInterval(Double(hour) * 3600))
        }
        let now = t0.addingTimeInterval(48 * 3600)
        XCTAssertEqual(h.lossPerDay(now: now)! / Double(gb), 4, accuracy: 0.01)
        XCTAssertEqual(h.daysUntil(free: 10 * gb, now: now)!, 8, accuracy: 0.05)
        XCTAssertNil(h.daysUntil(free: 45 * gb, now: now), "already below the floor: the threshold alert's job")
    }

    func testFlatOrGrowingSpaceGivesNoForecast() {
        var flat = DiskHistory(), growing = DiskHistory()
        for hour in stride(from: 0, through: 24, by: 1) {
            let at = t0.addingTimeInterval(Double(hour) * 3600)
            flat.record(free: 50 * gb - Int64(hour % 2) * (100 << 20), at: at) // jitter, no trend
            growing.record(free: 50 * gb + Int64(hour) * gb, at: at)
        }
        let now = t0.addingTimeInterval(24 * 3600)
        XCTAssertNil(flat.daysUntil(free: 10 * gb, now: now))
        XCTAssertNil(growing.daysUntil(free: 10 * gb, now: now))
    }

    func testHistorySurvivesARestartAndDropsOldSamples() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        var h = DiskHistory()
        h.record(free: 50 * gb, at: t0)
        h.record(free: 40 * gb, at: t0.addingTimeInterval(15 * 86_400))
        XCTAssertEqual(h.samples.count, 1, "two-week-old samples are dropped")
        h.save(to: url)
        XCTAssertEqual(DiskHistory(contentsOf: url), h)
    }
}

final class MemoryGrowthTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func chrome(_ gb: Double, pid: Int32 = 10) -> AppGroup {
        AppGroup(id: "/Applications/Chrome.app", kind: .app, name: "Chrome", bundleID: "com.google.Chrome", bundlePath: "/Applications/Chrome.app",
                 mainPID: pid, pids: [pid], memoryBytes: UInt64(gb * 1_073_741_824), cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
    }
    func at(minutes m: Double) -> Date { t0.addingTimeInterval(m * 60) }

    func testAnAppThatSwellsIsFlaggedFromItsLowPoint() {
        var m = MemoryGrowth()
        m.record([chrome(1.2)], now: at(minutes: 0))
        m.record([chrome(0.8)], now: at(minutes: 10))
        m.record([chrome(3.5)], now: at(minutes: 40))
        let g = m.growth(of: chrome(3.5), now: at(minutes: 40))
        XCTAssertEqual(g?.from, UInt64(0.8 * 1_073_741_824))
        XCTAssertEqual(g?.since, at(minutes: 10))
        XCTAssertEqual(Double(g!.freed) / 1_073_741_824, 2.7, accuracy: 0.01)
    }

    func testSmallOrEarlyOrProportionalGrowthIsNot() {
        var m = MemoryGrowth()
        m.record([chrome(0.5)], now: at(minutes: 0))
        XCTAssertNil(m.growth(of: chrome(2.5), now: at(minutes: 20)), "watched under 30 minutes")
        XCTAssertNil(m.growth(of: chrome(1.2), now: at(minutes: 60)), "under 1 GB of growth")
        var big = MemoryGrowth()
        big.record([chrome(4)], now: at(minutes: 0))
        XCTAssertNil(big.growth(of: chrome(5.5), now: at(minutes: 60)), "grew 1.5 GB but not to twice its size")
    }

    func testARestartStartsOverAndQuitAppsAreForgotten() {
        var m = MemoryGrowth()
        m.record([chrome(0.5)], now: at(minutes: 0))
        m.record([chrome(3, pid: 20)], now: at(minutes: 40)) // relaunched: new main process
        XCTAssertNil(m.growth(of: chrome(3, pid: 20), now: at(minutes: 41)))
        m.record([], now: at(minutes: 50))
        m.record([chrome(3, pid: 20)], now: at(minutes: 51))
        XCTAssertNil(m.growth(of: chrome(3, pid: 20), now: at(minutes: 90)), "low point is 3 GB after it was forgotten")
    }

    func testMemoryAlertOffersARestartWhenNothingIdleIsWorthQuitting() {
        let g = chrome(4)
        let f = FeatureVector(bundleID: g.habitKey, memoryMB: g.memoryMB, cpuPercent: 0, minutesSinceActive: 1, foregroundMinutesToday: 30,
                              avgDailyMinutes14d: 60, daysUsed14d: 10, launches7d: 3, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        let a = Assessment(group: g, features: f, score: 0.1, usedModel: false, verdict: .protected(.frontmost), cpuAverage: 0)
        let s = SystemSnapshot(totalMemory: 16 << 30, usedMemory: 15 << 30)
        let grown = ["com.google.Chrome": MemoryGrowth.Growth(from: 1 << 30, to: 4 << 30, since: t0)]
        let alert = AlertRecommender.memory(s, [a], grown: grown)
        XCTAssertEqual(alert.action, AlertAction(kind: .restart, target: "com.google.Chrome", label: "Restart Chrome"))
        XCTAssertTrue(alert.body.contains("free about 3.22 GB"), alert.body)
        XCTAssertNil(AlertRecommender.memory(s, [a]).action)
    }
}

