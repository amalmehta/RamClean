import XCTest
@testable import RamCleanCore

final class EasingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var on: Preferences { var p = Preferences(); p.easeEnabled = true; return p }

    private func app(_ name: String, cpu: Double, verdict: Verdict = .keep, pids: [Int32] = [10],
                     kind: GroupKind = .app, mb: Double = 500) -> Assessment {
        let g = AppGroup(id: name, kind: kind, name: name, bundleID: name, bundlePath: nil, mainPID: pids.first, pids: pids,
                         memoryBytes: UInt64(mb * 1_048_576), cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: name, memoryMB: mb, cpuPercent: cpu, minutesSinceActive: 60, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 0, daysUsed14d: 0, launches7d: 0, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        return Assessment(group: g, features: f, score: 0.9, usedModel: false, verdict: verdict, cpuAverage: cpu)
    }

    func testOffByDefaultAndSurvivesOldSettings() throws {
        XCTAssertFalse(Preferences().easeEnabled)
        var ledger = EaseLedger()
        XCTAssertTrue(ledger.update([app("Chrome", cpu: 150)], prefs: Preferences(), now: now).isEmpty)
        let old = try JSONDecoder().decode(Preferences.self, from: Data(#"{"checkInterval":30}"#.utf8))
        XCTAssertFalse(old.easeEnabled)
        var saved = Preferences(); saved.easeEnabled = true
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(saved)).easeEnabled)
    }

    func testEasesOnlyUnprotectedDockAppsOverTheHogLine() {
        var ledger = EaseLedger()
        let change = ledger.update([
            app("Chrome", cpu: 150, pids: [10, 11]),
            app("Deadweight", cpu: 60, verdict: .deadweight, pids: [20]),
            app("Quiet", cpu: 59, pids: [30]),
            app("Front", cpu: 300, verdict: .protected(.frontmost), pids: [40]),
            app("Xcode", cpu: 300, verdict: .protected(.busy(.building(tool: "swift-frontend"))), pids: [50]),
            app("Music", cpu: 90, verdict: .protected(.busy(.playingAudio)), pids: [60]),
            app("Pinned", cpu: 90, verdict: .protected(.alwaysKeep), pids: [70]),
            app("Agent", cpu: 300, pids: [80], kind: .background),
            app("Tool", cpu: 300, pids: [90], kind: .commandLine),
        ], prefs: on, now: now)
        XCTAssertEqual(change.slow, [10, 11, 20])
        XCTAssertEqual(change.started.map { $0.key }, ["Chrome", "Deadweight"])
        XCTAssertEqual(ledger.keys, ["Chrome", "Deadweight"])
        XCTAssertTrue(change.restore.isEmpty)
    }

    func testStaysEasedWhileItsCPUIsLowAndNewHelpersJoin() {
        var ledger = EaseLedger()
        _ = ledger.update([app("Chrome", cpu: 150, pids: [10, 11])], prefs: on, now: now)
        // Slowed, it now uses little: that mustn't undo the easing, or it would flip every few checks.
        let next = ledger.update([app("Chrome", cpu: 3, pids: [10, 11, 12])], prefs: on, now: now.addingTimeInterval(15))
        XCTAssertEqual(next.slow, [12])
        XCTAssertTrue(next.restore.isEmpty)
        XCTAssertTrue(next.started.isEmpty)
        XCTAssertEqual(ledger.allPIDs, [10, 11, 12])
        XCTAssertTrue(ledger.update([app("Chrome", cpu: 3, pids: [10, 11, 12])], prefs: on, now: now).isEmpty)
    }

    func testRestoredWhenYouSwitchToItOrItGetsBusy() {
        for reason in [ProtectionReason.frontmost, .busy(.playingAudio), .alwaysKeep, .recentlyUsed(minutes: 1)] {
            var ledger = EaseLedger()
            _ = ledger.update([app("Chrome", cpu: 150, pids: [10, 11])], prefs: on, now: now)
            let change = ledger.update([app("Chrome", cpu: 150, verdict: .protected(reason), pids: [10, 11, 12])], prefs: on, now: now)
            XCTAssertEqual(change.restore, [10, 11, 12], "\(reason)")
            XCTAssertEqual(change.ended, ["Chrome"])
            XCTAssertTrue(ledger.keys.isEmpty)
        }
    }

    func testTurningItOffRestoresEverything() {
        var ledger = EaseLedger()
        _ = ledger.update([app("Chrome", cpu: 150, pids: [10]), app("Slack", cpu: 80, pids: [20])], prefs: on, now: now)
        let change = ledger.update([app("Chrome", cpu: 150, pids: [10]), app("Slack", cpu: 80, pids: [20])], prefs: Preferences(), now: now)
        XCTAssertEqual(change.restore.sorted(), [10, 20])
        XCTAssertTrue(change.slow.isEmpty)
        XCTAssertTrue(ledger.keys.isEmpty)
    }

    func testAnAppThatQuitIsForgottenWithoutTouchingItsOldPIDs() {
        var ledger = EaseLedger()
        _ = ledger.update([app("Chrome", cpu: 150, pids: [10])], prefs: on, now: now)
        let change = ledger.update([], prefs: on, now: now)
        XCTAssertTrue(change.restore.isEmpty, "the pids may belong to something else by now")
        XCTAssertEqual(change.ended, ["Chrome"])
        XCTAssertTrue(ledger.keys.isEmpty)
    }

    func testRemoveHandsBackThePIDsAndSurvivesSaving() throws {
        var ledger = EaseLedger()
        _ = ledger.update([app("Chrome", cpu: 150, pids: [11, 10]), app("Slack", cpu: 80, pids: [20])], prefs: on, now: now)
        let saved = try JSONDecoder().decode(EaseLedger.self, from: JSONEncoder().encode(ledger))
        XCTAssertEqual(saved, ledger)
        XCTAssertEqual(ledger.remove("Chrome"), [10, 11])
        XCTAssertEqual(ledger.remove("Chrome"), [])
        XCTAssertEqual(ledger.removeAll(), [20])
        XCTAssertTrue(ledger.keys.isEmpty)
    }

    func testAnEasedAppIsntSuggestedForItsCPU() {
        var prefs = on; prefs.memoryTriggerPercent = 99
        let hog = app("Chrome", cpu: 150, verdict: .deadweight)
        let calm = SystemSnapshot(totalMemory: 100, usedMemory: 10)
        let policy = SuggestionPolicy(prefs: prefs)
        XCTAssertNotNil(policy.pick(from: [hog], system: calm, lastNotified: [:], lastAnyNotification: nil, now: now))
        XCTAssertNil(policy.pick(from: [hog], system: calm, lastNotified: [:], lastAnyNotification: nil, eased: ["Chrome"], now: now))
    }

    /// The real call, on a process of our own: macOS accepts both directions.
    func testSlowingAndRestoringARealProcess() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["30"]
        try p.run()
        defer { p.terminate() }
        XCTAssertTrue(Ease.slow(p.processIdentifier))
        XCTAssertTrue(Ease.restore(p.processIdentifier))
        XCTAssertFalse(Ease.slow(0), "0 would mean RamClean itself")
        XCTAssertFalse(Ease.slow(-1))
    }

    func testBacksOffWhileTheMacIsOverloadedAndComesBackBelowTheLowerLine() {
        var ledger = EaseLedger()
        let hog = [app("Chrome", cpu: 150, pids: [10, 11])]
        XCTAssertTrue(ledger.update(hog, prefs: on, loadPerCore: 2.0, now: now).isEmpty, "overloaded: nothing is eased")
        XCTAssertTrue(ledger.backedOff)
        XCTAssertTrue(ledger.update(hog, prefs: on, loadPerCore: 1.6, now: now).isEmpty, "still over the lower line")
        XCTAssertEqual(ledger.update(hog, prefs: on, loadPerCore: 1.4, now: now).slow, [10, 11])
        XCTAssertFalse(ledger.backedOff)
        XCTAssertTrue(ledger.update(hog, prefs: on, loadPerCore: 1.9, now: now).isEmpty, "under the back-off line: stays eased")
        let change = ledger.update(hog, prefs: on, loadPerCore: 3, now: now)
        XCTAssertEqual(change.restore, [10, 11], "overloaded: eased apps get their speed back")
        XCTAssertTrue(ledger.keys.isEmpty)
        XCTAssertTrue(ledger.backedOff)
    }

    func testBackOffIsntSavedAndAnOldSavedLedgerStillLoads() throws {
        var ledger = EaseLedger()
        _ = ledger.update([app("Chrome", cpu: 150)], prefs: on, loadPerCore: 5, now: now)
        XCTAssertFalse(try JSONDecoder().decode(EaseLedger.self, from: JSONEncoder().encode(ledger)).backedOff)
        let old = Data(#"{"eased":{"Chrome":{"name":"Chrome","pids":[10,11],"since":0,"cpu":150}}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(EaseLedger.self, from: old).allPIDs, [10, 11])
    }

    func testOnBatteryOrHotTheLineIsHalfAndPluggingInDoesntRestore() {
        XCTAssertEqual(EaseLedger.line(prefs: on, saving: false), on.cpuHogPercent)
        XCTAssertEqual(EaseLedger.line(prefs: on, saving: true), on.cpuHogPercent / 2)
        var ledger = EaseLedger()
        let mild = [app("Slack", cpu: on.cpuHogPercent / 2 + 1, pids: [20]), app("Notes", cpu: on.cpuHogPercent / 2 - 1, pids: [30]),
                    app("Music", cpu: 150, verdict: .protected(.busy(.playingAudio)), pids: [40])]
        XCTAssertTrue(ledger.update(mild, prefs: on, now: now).isEmpty, "plugged in and cool: under the line")
        XCTAssertEqual(ledger.update(mild, prefs: on, saving: true, now: now).slow, [20], "protections still hold")
        XCTAssertTrue(ledger.update(mild, prefs: on, saving: false, now: now).isEmpty, "plugged back in: stays eased")
        XCTAssertEqual(ledger.keys, ["Slack"])
        var off = on; off.easeEnabled = false
        var none = EaseLedger()
        XCTAssertTrue(none.update(mild, prefs: off, saving: true, now: now).isEmpty, "never when easing is off")
        XCTAssertTrue(none.update(mild, prefs: on, loadPerCore: 3, saving: true, now: now).isEmpty, "overload still wins")
    }

    func testTheCPUAlertDoesntOfferToQuitAnEasedApp() {
        let s = SystemSnapshot(totalMemory: 1000, usedMemory: 500, pressure: .normal)
        let list = [app("Forge", cpu: 120), app("Slack", cpu: 40)]
        XCTAssertEqual(AlertRecommender.cpu(s, list).action?.target, "Forge")
        let one = AlertRecommender.cpu(s, list, eased: ["Forge"])
        XCTAssertEqual(one.action?.target, "Slack")
        XCTAssertFalse(one.body.contains("Forge"))
        let none = AlertRecommender.cpu(s, list, eased: ["Forge", "Slack"])
        XCTAssertNil(none.action)
        XCTAssertTrue(none.body.contains("Forge") && none.body.contains("already eased"), none.body)
        XCTAssertEqual(AlertRecommender.cpu(s, list, builds: [], buildLimit: 3, eased: ["Forge"]), one)
    }

    func testSavingReadsThePowerStateWithoutCrashing() {
        _ = Ease.saving()
    }

    func testLoadPerCoreReadsSomethingSensible() throws {
        let load = try XCTUnwrap(Ease.loadPerCore())
        XCTAssertGreaterThanOrEqual(load, 0)
        XCTAssertLessThan(load, 100_000)
    }
}
