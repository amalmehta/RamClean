import XCTest
@testable import RamCleanCore

/// The habit log's per-check costs: stats from day keys worked out once, and saving on a timer.
final class HabitStoreSpeedTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private var habitsFile: URL { dir.appendingPathComponent("habits.json") }
    private func written() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: habitsFile.path))?[.modificationDate] as? Date
    }

    func testStatsWithPrecomputedDaysMatchStats() {
        let store = HabitStore(directory: dir, now: now.addingTimeInterval(-20 * 86_400))
        for d in 0..<20 {
            let day = now.addingTimeInterval(-Double(d) * 86_400)
            store.creditForeground(key: "a", name: "A", seconds: Double(d * 100 + 30), at: day)
            if d % 3 == 0 { store.recordLaunch(key: "a", name: "A", at: day) }
        }
        let days = store.recentDays(now)
        XCTAssertEqual(days.count, 14)
        XCTAssertEqual(days.first, store.dayKey(now))
        XCTAssertEqual(store.stats(for: "a", now: now, days: days), store.stats(for: "a", now: now))
        XCTAssertEqual(store.stats(for: "never", now: now, days: days), store.stats(for: "never", now: now))
    }

    func testUsageTimeIsSavedAtMostEveryFiveMinutes() throws {
        let store = HabitStore(directory: dir, now: now)
        store.creditForeground(key: "a", name: "A", seconds: 15, at: now)
        store.saveIfDue(now: now)                                   // first save goes out at once
        XCTAssertNotNil(written())
        try FileManager.default.removeItem(at: habitsFile)
        for s in stride(from: 15.0, to: 300, by: 15) {              // a check every 15 s
            store.creditForeground(key: "a", name: "A", seconds: 15, at: now.addingTimeInterval(s))
            store.saveIfDue(now: now.addingTimeInterval(s))
        }
        XCTAssertNil(written(), "usage time waits for the five-minute save")
        store.saveIfDue(now: now.addingTimeInterval(300))
        XCTAssertNotNil(written())
        // Nothing changed: nothing written, however long it's been.
        try FileManager.default.removeItem(at: habitsFile)
        store.saveIfDue(now: now.addingTimeInterval(3600))
        XCTAssertNil(written())
    }

    func testAnswersAreSavedOnTheNextCheck() throws {
        let store = HabitStore(directory: dir, now: now)
        store.creditForeground(key: "a", name: "A", seconds: 15, at: now)
        store.saveIfDue(now: now)
        try FileManager.default.removeItem(at: habitsFile)
        store.recordDecision(.kept, key: "a", name: "A", at: now.addingTimeInterval(20))
        store.saveIfDue(now: now.addingTimeInterval(30))
        XCTAssertNotNil(written())
        let reloaded = HabitStore(directory: dir, now: now)
        XCTAssertEqual(reloaded.habits["a"]?.timesKept, 1)
    }
}
