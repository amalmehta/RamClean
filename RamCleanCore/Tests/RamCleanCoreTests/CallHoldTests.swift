import XCTest
@testable import RamCleanCore

final class CallHoldTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private func group(_ name: String, _ kind: GroupKind, _ pids: [Int32]) -> AppGroup {
        AppGroup(id: name, kind: kind, name: name, bundleID: nil, bundlePath: nil, mainPID: pids.first, pids: pids,
                 memoryBytes: 0, cpuPercent: 0, hostedCommands: [], hostedCPUPercent: 0)
    }

    func testOnByDefaultAndSurvivesOldSettings() throws {
        XCTAssertTrue(Preferences().holdQuestionsOnCalls)
        XCTAssertTrue(try JSONDecoder().decode(Preferences.self, from: Data(#"{"checkInterval":30}"#.utf8)).holdQuestionsOnCalls)
        var off = Preferences(); off.holdQuestionsOnCalls = false
        XCTAssertFalse(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(off)).holdQuestionsOnCalls)
    }

    func testOnlyADockAppUsingTheMicrophoneCounts() {
        let groups = [group("Zoom", .app, [10, 11]), group("Chrome", .app, [20, 21]), group("corespeechd", .background, [30])]
        XCTAssertNil(CallHold.app(recording: [], groups: groups))
        XCTAssertNil(CallHold.app(recording: [30], groups: groups), "a background listener isn't a call")
        XCTAssertNil(CallHold.app(recording: [99], groups: groups))
        XCTAssertEqual(CallHold.app(recording: [21], groups: groups), "Chrome", "a helper counts for its app")
        XCTAssertEqual(CallHold.app(recording: [11, 21, 30], groups: groups), "Chrome", "steady: the first by name")
    }

    func testHoldsWhileTheMicrophoneIsInUseAndStopsWhenItsLetGo() {
        var hold = CallHold()
        XCTAssertFalse(hold.update(micInUse: false, now: at(0)))
        XCTAssertTrue(hold.update(micInUse: true, now: at(10)))
        XCTAssertTrue(hold.update(micInUse: true, now: at(3600)))
        XCTAssertFalse(hold.update(micInUse: false, now: at(3610)))
    }

    func testAMicrophoneNeverLetGoStopsHoldingAfterTwoHours() {
        var hold = CallHold()
        XCTAssertTrue(hold.update(micInUse: true, now: at(0)))
        XCTAssertTrue(hold.update(micInUse: true, now: at(CallHold.longest - 1)))
        XCTAssertFalse(hold.update(micInUse: true, now: at(CallHold.longest)))
        XCTAssertFalse(hold.update(micInUse: true, now: at(CallHold.longest * 3)), "not again until it's let go")
        XCTAssertFalse(hold.update(micInUse: false, now: at(CallHold.longest * 3 + 10)))
        XCTAssertTrue(hold.update(micInUse: true, now: at(CallHold.longest * 3 + 20)), "a new call holds again")
    }

    func testThePanelLineNamesTheApp() {
        XCTAssertEqual(CallHold.note("Zoom"), "Holding questions while Zoom uses the microphone")
    }

    func testTheMonitorReportsWhatIsTakingSoundIn() {
        let monitor = AudioMonitor(source: { [1] }, micSource: { [2, 3] })
        XCTAssertEqual(monitor.micPids(), [], "nothing until the first read")
        XCTAssertEqual(monitor.pids(), [1])
        XCTAssertEqual(monitor.micPids(), [2, 3])
    }
}
