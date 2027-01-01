import XCTest
@testable import RamCleanCore

final class QuietWorkTests: XCTestCase {
    private var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
    /// 2027-01-15 12:00 UTC.
    private let now = Date(timeIntervalSince1970: 1_800_014_400)

    private func event(_ kind: HabitEventKind, _ name: String, hoursAgo: Double = 1, detail: String? = nil, mb: UInt64? = nil) -> HabitEvent {
        HabitEvent(date: now.addingTimeInterval(-hoursAgo * 3600), kind: kind, key: name, name: name, detail: detail,
                   bytes: mb.map { $0 * 1_048_576 })
    }

    func testNothingDoneSaysNothing() {
        XCTAssertNil(QuietWork.today([], now: now, calendar: calendar))
        let yours = [event(.quitBySuggestion, "Slack", mb: 500), event(.kept, "Chrome"), event(.launched, "Xcode"),
                     event(.restarted, "Mail", detail: "to free about 2 GB it had built up"), event(.movedToTrash, "DerivedData", mb: 900)]
        XCTAssertNil(QuietWork.today(yours, now: now, calendar: calendar), "only what RamClean did by itself counts")
    }

    func testOneLineWithEverythingItDid() {
        let events = [
            event(.eased, "Chrome", hoursAgo: 3), event(.eased, "Chrome", hoursAgo: 2), event(.eased, "Slack", hoursAgo: 1),
            event(.autoQuit, "Zoom", mb: 1024), event(.autoQuit, "Figma", mb: 1024),
            event(.restarted, "Mail", detail: QuietWork.awayPrefix + ", to free about 2 GB it had built up"),
            event(.autoTrashed, "node_modules", mb: 3072),
        ]
        XCTAssertEqual(QuietWork.today(events, now: now, calendar: calendar),
                       "Today: eased Chrome and Slack · quit 2 idle apps (2 GB) · restarted Mail while you were away · cleared 3 GB of old build folders")
    }

    func testOnlyTodayCounts() {
        let events = [event(.eased, "Chrome", hoursAgo: 13), event(.autoQuit, "Zoom", hoursAgo: 30, mb: 500), event(.eased, "Later", hoursAgo: -1)]
        XCTAssertNil(QuietWork.today(events, now: now, calendar: calendar), "yesterday's work and a clock that jumped don't count")
        XCTAssertEqual(QuietWork.today(events + [event(.autoQuit, "Slack")], now: now, calendar: calendar), "Today: quit 1 idle app")
    }

    func testLongListsAreShortened() {
        let events = ["A", "B", "C", "D"].enumerated().map { event(.eased, $1, hoursAgo: Double(4 - $0)) }
        XCTAssertEqual(QuietWork.today(events, now: now, calendar: calendar), "Today: eased A, B and 2 more")
    }
}
