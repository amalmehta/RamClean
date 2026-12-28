import XCTest
@testable import RamCleanCore

final class KeepAliveTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("KeepAlive-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testQuittingOnPurposeStaysClosed() {
        var p = RelaunchPolicy()
        XCTAssertEqual(p.next(intent: .user, ranFor: 5000), .stop)
        XCTAssertEqual(p.next(intent: .user, ranFor: 1), .stop)
    }

    func testAnyOtherExitReopensQuickly() {
        var p = RelaunchPolicy()
        for _ in 0..<5 { XCTAssertEqual(p.next(intent: nil, ranFor: 3600), .relaunch(after: 2)) }
    }

    func testRepeatedFailuresToStartBackOffThenRecover() {
        var p = RelaunchPolicy()
        let delays = (0..<10).map { _ in p.next(intent: nil, ranFor: 1) }
        XCTAssertEqual(delays, [2, 4, 8, 16, 32, 64, 128, 256, 300, 300].map { .relaunch(after: $0) })
        for _ in 0..<2000 { _ = p.next(intent: nil, ranFor: 0) } // no overflow
        XCTAssertEqual(p.next(intent: nil, ranFor: 61), .relaunch(after: 2))
    }

    func testACancelledLogoutBringsItBackAfterAWhile() {
        var p = RelaunchPolicy()
        XCTAssertEqual(p.next(intent: .sessionEnding, ranFor: 3600), .relaunch(after: 60))
    }

    func testMarkerRoundTripsAndIgnoresJunk() throws {
        let m = QuitMarker(directory: dir)
        XCTAssertNil(m.read())
        for i in [QuitIntent.user, .sessionEnding] { XCTAssertTrue(m.write(i)); XCTAssertEqual(m.read(), i) }
        try Data("user\n".utf8).write(to: m.url) // as a shell script might write it
        XCTAssertEqual(m.read(), .user)
        try Data("???".utf8).write(to: m.url)
        XCTAssertNil(m.read())
        m.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: m.url.path))
    }

    func testOnlyRamCleanItselfCounts() {
        XCTAssertTrue(RunningCopy.isRamClean(path: "/Applications/RamClean.app/Contents/MacOS/RamClean"))
        XCTAssertFalse(RunningCopy.isRamClean(path: "/Applications/RamClean.app/Contents/MacOS/RamClean Keeper"))
        XCTAssertFalse(RunningCopy.isRamClean(path: "/Applications/RamClean.app/Contents/MacOS/RamClean Trainer"))
    }

    func testFindsARunningProcess() {
        let mine = ProcessInfo.processInfo.processIdentifier
        var buf = [CChar](repeating: 0, count: 4096)
        XCTAssertGreaterThan(proc_pidpath(mine, &buf, 4096), 0)
        let path = String(cString: buf)
        XCTAssertNotNil(RunningCopy.pid { $0 == path })
        XCTAssertNil(RunningCopy.pid { $0 == "/no/such/app" })
    }

    func testOnlyOneCopyHoldsTheLock() {
        var first = InstanceLock(directory: dir)
        XCTAssertNotNil(first)
        XCTAssertNil(InstanceLock(directory: dir))
        first = nil
        XCTAssertNotNil(InstanceLock(directory: dir))
    }
}

final class SafeFileTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("SafeFile-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        chmod(dir.path, 0o700)
        try? FileManager.default.removeItem(at: dir)
    }

    func testDamagedHabitsAreKeptNotOverwritten() throws {
        let file = dir.appendingPathComponent("habits.json")
        let damaged = Data("{\"com.a\":{\"key\":".utf8)
        try damaged.write(to: file)
        let store = HabitStore(directory: dir)
        XCTAssertTrue(store.habits.isEmpty)
        store.creditForeground(key: "com.b", name: "B", seconds: 60, at: Date())
        store.save()
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("habits.damaged-") }
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(kept[0])), damaged)
        XCTAssertNotNil(HabitStore(directory: dir).habits["com.b"])
    }

    func testAFailedSaveIsTriedAgain() throws {
        let store = HabitStore(directory: dir)
        store.creditForeground(key: "com.a", name: "A", seconds: 60, at: Date())
        chmod(dir.path, 0o500) // nothing can be created here, as on a full disk
        store.save()
        XCTAssertTrue(HabitStore(directory: dir).habits.isEmpty)
        chmod(dir.path, 0o700)
        store.save()
        XCTAssertNotNil(HabitStore(directory: dir).habits["com.a"])
    }

    func testAnUnwritableLogIsNeverReplaced() throws {
        let log = dir.appendingPathComponent("events.jsonl")
        XCTAssertTrue(SafeFile.append(Data("one".utf8), to: log))
        chmod(log.path, 0o400)
        XCTAssertFalse(SafeFile.append(Data("two".utf8), to: log))
        chmod(log.path, 0o600)
        XCTAssertTrue(SafeFile.append(Data("three".utf8), to: log))
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "one\nthree\n")
    }

    /// A real full disk: a 1 MB volume, filled. The old code crashed here.
    func testAFullDiskNeitherCrashesNorTearsTheLog() throws {
        let image = dir.appendingPathComponent("tiny.dmg"), mount = dir.appendingPathComponent("vol")
        func hdiutil(_ args: [String]) throws -> Int32 { try ToolRunner.run(["/usr/bin/hdiutil"] + args, timeout: 60).status }
        guard try hdiutil(["create", "-size", "1m", "-fs", "HFS+", "-volname", "tiny", image.path]) == 0,
              try hdiutil(["attach", image.path, "-nobrowse", "-mountpoint", mount.path]) == 0 else {
            throw XCTSkip("Can't make a disk image here")
        }
        defer { _ = try? hdiutil(["detach", mount.path, "-force"]) }
        let log = mount.appendingPathComponent("events.jsonl")
        let line = Data(repeating: 0x61, count: 3000)
        var ok = 0
        while ok < 2000, SafeFile.append(line, to: log) { ok += 1 }
        XCTAssertGreaterThan(ok, 0)
        XCTAssertLessThan(ok, 2000, "the volume never filled")
        XCTAssertFalse(SafeFile.append(line, to: log))
        XCTAssertEqual(try Data(contentsOf: log).count, ok * 3001)
    }
}
