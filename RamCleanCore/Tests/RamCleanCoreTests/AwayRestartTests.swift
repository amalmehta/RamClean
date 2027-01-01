import XCTest
@testable import RamCleanCore

final class AwayRestartTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let gb: UInt64 = 1 << 30
    private var on: Preferences { var p = Preferences(); p.restartSwollenWhileAway = true; return p }

    private func app(_ name: String, verdict: Verdict = .keep, kind: GroupKind = .app) -> Assessment {
        let g = AppGroup(id: name, kind: kind, name: name, bundleID: name, bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: 4 * gb, cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
        let f = FeatureVector(bundleID: name, memoryMB: 4096, cpuPercent: 0, minutesSinceActive: 60, foregroundMinutesToday: 0,
                              avgDailyMinutes14d: 60, daysUsed14d: 14, launches7d: 7, hourOfDay: 12, isWeekend: 0,
                              playingAudio: 0, timesKept: 0, timesQuit: 0)
        return Assessment(group: g, features: f, score: 0.2, usedModel: false, verdict: verdict, cpuAverage: 0)
    }

    private func grew(_ gbs: UInt64) -> MemoryGrowth.Growth {
        MemoryGrowth.Growth(from: gb, to: gb + gbs * gb, since: now.addingTimeInterval(-7200))
    }

    private func pick(_ list: [Assessment], grown: [String: MemoryGrowth.Growth], prefs: Preferences? = nil, away: TimeInterval? = 900,
                      keepsWindows: Bool = true, canSeeUnsaved: Bool = true, last: [String: Date] = [:]) -> [String] {
        AwayRestartPolicy(prefs: prefs ?? on).apps(list, grown: grown, awayFor: away, keepsWindows: keepsWindows,
                                                  canSeeUnsaved: canSeeUnsaved, last: last, now: now).map(\.group.name)
    }

    func testOffByDefaultAndOldSettingsStillLoad() throws {
        XCTAssertFalse(Preferences().restartSwollenWhileAway)
        XCTAssertEqual(pick([app("Chrome")], grown: ["Chrome": grew(3)], prefs: Preferences()), [])
        XCTAssertFalse(try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8)).restartSwollenWhileAway)
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(on)).restartSwollenWhileAway)
    }

    func testOnlyWhenAwayLongEnoughWindowsComeBackAndUnsavedCanBeSeen() {
        let list = [app("Chrome")], grown = ["Chrome": grew(3)]
        XCTAssertEqual(pick(list, grown: grown), ["Chrome"])
        XCTAssertEqual(pick(list, grown: grown, away: nil), [], "you're at the Mac")
        XCTAssertEqual(pick(list, grown: grown, away: 599), [], "only just stepped away")
        XCTAssertEqual(pick(list, grown: grown, away: 600), ["Chrome"])
        XCTAssertEqual(pick(list, grown: grown, keepsWindows: false), [], "macOS would close its windows")
        XCTAssertEqual(pick(list, grown: grown, canSeeUnsaved: false), [], "no Accessibility: can't rule out unsaved work")
    }

    func testOnlySwollenAppsYouKeepBiggestFirst() {
        let list = [
            app("Slack"), app("Chrome"), app("Notes"),
            app("Old", verdict: .deadweight),
            app("Front", verdict: .protected(.frontmost)),
            app("Recent", verdict: .protected(.recentlyUsed(minutes: 5))),
            app("Music", verdict: .protected(.busy(.playingAudio))),
            app("Pinned", verdict: .protected(.alwaysKeep)),
            app("Agent", kind: .menuBar),
        ]
        var grown = Dictionary(uniqueKeysWithValues: list.map { ($0.group.name, grew(2)) })
        grown["Chrome"] = grew(5)
        grown["Notes"] = nil
        XCTAssertEqual(pick(list, grown: grown), ["Chrome", "Slack"])
    }

    func testTheSameAppAtMostOnceADay() {
        let list = [app("Chrome")], grown = ["Chrome": grew(3)]
        XCTAssertEqual(pick(list, grown: grown, last: ["Chrome": now.addingTimeInterval(-86_399)]), [])
        XCTAssertEqual(pick(list, grown: grown, last: ["Chrome": now.addingTimeInterval(-86_400)]), ["Chrome"])
        XCTAssertEqual(pick(list, grown: grown, last: ["Slack": now]), ["Chrome"])
    }

    func testNotice() {
        XCTAssertNil(AwayRestartPolicy.notice([]))
        let one = AwayRestartPolicy.notice([("Chrome", 3 * gb)])
        XCTAssertEqual(one?.title, "Restarted Chrome while you were away")
        XCTAssertEqual(one?.body, "Freed about 3 GB it had built up. No unsaved changes, and macOS reopened its windows.")
        let two = AwayRestartPolicy.notice([("Chrome", 3 * gb), ("Slack", gb)])
        XCTAssertEqual(two?.title, "Restarted Chrome and Slack while you were away")
        XCTAssertEqual(two?.body, "Freed about 4 GB they had built up. No unsaved changes, and macOS reopened their windows.")
    }
}
