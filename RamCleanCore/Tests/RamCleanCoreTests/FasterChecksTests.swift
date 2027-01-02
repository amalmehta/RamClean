import XCTest
@testable import RamCleanCore

/// The cheaper check (2026-12-31): one call lists every process, grouping files each process with
/// one lookup, and CPU averages are updated in place. These pin that the answers didn't change.
final class FasterChecksTests: XCTestCase {
    // MARK: Processes

    func testSamplerReadsThisProcessFromTheList() throws {
        let sampler = ProcessSampler()
        let all = sampler.sample()
        let me = try XCTUnwrap(all.first { $0.pid == getpid() })
        XCTAssertEqual(me.ppid, getppid())
        XCTAssertEqual(me.uid, getuid())
        XCTAssertFalse(me.name.isEmpty)
        XCTAssertTrue(me.path.hasPrefix("/"), me.path)
        XCTAssertGreaterThan(me.footprintBytes, 0)
        XCTAssertEqual(me.bundlePath, AppGrouper.bundlePath(for: me.path))
        XCTAssertEqual(Set(all.map(\.pid)).count, all.count, "each process once")
        XCTAssertTrue(all.allSatisfy { $0.uid == getuid() }, "only this user's processes")
        // The second look reuses names and paths, and gives the same ones.
        let again = try XCTUnwrap(sampler.sample().first { $0.pid == getpid() })
        XCTAssertEqual(again.name, me.name)
        XCTAssertEqual(again.path, me.path)
    }

    func testSamplerSeesAProcessStartAndItsParent() throws {
        let sampler = ProcessSampler()
        _ = sampler.sample()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        let seen = try XCTUnwrap(sampler.sample().first { $0.pid == child.processIdentifier })
        XCTAssertEqual(seen.name, "sleep")
        XCTAssertEqual(seen.path, "/bin/sleep")
        XCTAssertEqual(seen.ppid, getpid())
        child.terminate(); child.waitUntilExit()
        XCTAssertNil(sampler.sample().first { $0.pid == child.processIdentifier })
    }

    /// `script` runs a command in a new terminal. The flag for that was read wrongly until 2027-01-01,
    /// so nothing ever looked like it ran in one, and made-up processes in the other tests hid it.
    func testSamplerKnowsWhatRunsInATerminal() throws {
        let inTerminal = Process(), plain = Process()
        inTerminal.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        inTerminal.arguments = ["-q", "/dev/null", "/bin/sleep", "41"]
        inTerminal.standardInput = FileHandle.nullDevice; inTerminal.standardOutput = FileHandle.nullDevice
        plain.executableURL = URL(fileURLWithPath: "/bin/sleep"); plain.arguments = ["41"]
        try inTerminal.run(); try plain.run()
        defer { inTerminal.terminate(); plain.terminate() }
        let sampler = ProcessSampler()
        let seen = Opening.wait(20, every: 0.1) { sampler.sample().first { $0.ppid == inTerminal.processIdentifier && $0.name == "sleep" } }
        let child = try XCTUnwrap(seen)
        defer { kill(child.pid, SIGTERM) }
        XCTAssertTrue(child.hasTTY)
        let all = sampler.sample()
        let me = try XCTUnwrap(all.first { $0.pid == getpid() })
        XCTAssertEqual(all.first { $0.pid == plain.processIdentifier }?.hasTTY, me.hasTTY, "only what's in a terminal")

        // And the app it runs in is protected for it.
        let app = RunningAppInfo(pid: getpid(), bundleID: "test.terminal", name: "Terminal", bundlePath: "/Applications/T.app", isRegular: true)
        let host = try XCTUnwrap(AppGrouper.group(all, apps: [app]).first { $0.bundleID == "test.terminal" })
        XCTAssertTrue(host.hostedCommands.contains("sleep"), "\(host.hostedCommands)")
        let reason = ProtectionRules.reason(for: host, ProtectionContext(prefs: Preferences(), frontmostKey: nil, selfBundleID: nil, activeWork: nil,
                                                                        cpuAverage: 0, minutesSinceActive: 9999))
        guard case .hostsCommandLine = reason else { return XCTFail("\(String(describing: reason))") }
    }

    /// Terminal (100) → login (200, root's) → zsh (300).
    func testTheShellsParentIsFoundPastLogin() {
        let parents: [Int32: Int32] = [300: 200, 200: 100, 100: 1, 500: 1]
        func up(_ pid: Int32, own: Set<Int32>) -> Int32 { ProcessSampler.nearestOwn(above: pid, isOwn: own.contains, parent: { parents[$0] }) }
        XCTAssertEqual(up(200, own: [100, 300]), 100)
        XCTAssertEqual(up(500, own: [100]), 500, "nothing of yours above it")
        XCTAssertEqual(up(999, own: [100]), 999, "gone")
        XCTAssertEqual(ProcessSampler.nearestOwn(above: 7, isOwn: { _ in false }, parent: { $0 }), 7, "no endless loop")
    }

    func testBundlePathFollowsThePath() {
        var p = ProcessSnapshot(pid: 5, ppid: 1, name: "Helper", path: "/Applications/A.app/Contents/Frameworks/H.app/Contents/MacOS/Helper",
                                footprintBytes: 1)
        XCTAssertEqual(p.bundlePath, "/Applications/A.app")
        p.path = "/usr/bin/node"
        XCTAssertNil(p.bundlePath)
    }

    // MARK: Grouping

    func testGroupingFilesEveryKindOfProcess() {
        func p(_ pid: Int32, _ ppid: Int32, _ name: String, _ path: String, mb: UInt64 = 1, cpu: Double = 0, tty: Bool = false) -> ProcessSnapshot {
            ProcessSnapshot(pid: pid, ppid: ppid, name: name, path: path, footprintBytes: mb << 20, cpuPercent: cpu, hasTTY: tty)
        }
        let processes = [
            p(10, 1, "Terminal", "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", mb: 100),
            p(11, 10, "login", "/usr/bin/login", tty: true),
            p(12, 11, "zsh", "/bin/zsh", tty: true),
            p(13, 12, "claude", "/opt/homebrew/bin/claude", mb: 300, cpu: 40, tty: true),
            p(20, 1, "Chrome", "/Applications/Chrome.app/Contents/MacOS/Chrome", mb: 500, cpu: 2),
            p(21, 20, "Chrome Helper", "/Applications/Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Chrome Helper", mb: 700, cpu: 3),
            p(30, 1, "Updater", "/Library/Vendor/Updater.app/Contents/MacOS/Updater", mb: 20),
            p(40, 1, "trustd", "/usr/libexec/trustd", mb: 5),
            p(41, 1, "trustd", "/usr/libexec/trustd", mb: 6),
            p(50, 1, "Scratch", "", mb: 9), // an app with no bundle path
            p(60, 99, "vim", "/usr/bin/vim", mb: 4, tty: true), // its terminal isn't in the list
        ]
        let apps = [
            RunningAppInfo(pid: 10, bundleID: "com.apple.Terminal", name: "Terminal", bundlePath: "/System/Applications/Utilities/Terminal.app", isRegular: true),
            RunningAppInfo(pid: 20, bundleID: "com.google.Chrome", name: "Google Chrome", bundlePath: "/Applications/Chrome.app", isRegular: true),
            RunningAppInfo(pid: 50, bundleID: nil, name: "Scratch", bundlePath: nil, isRegular: false),
        ]
        let groups = AppGrouper.group(processes, apps: apps)
        let by = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        XCTAssertEqual(Set(by.keys), ["/System/Applications/Utilities/Terminal.app", "/Applications/Chrome.app", "/Library/Vendor/Updater.app",
                                      "proc:trustd", "pid:50", "cli:login", "cli:zsh", "cli:claude", "cli:vim"])
        XCTAssertEqual(groups.map(\.memoryBytes), groups.map(\.memoryBytes).sorted(by: >), "biggest first")

        let chrome = by["/Applications/Chrome.app"]!
        XCTAssertEqual(chrome.kind, .app)
        XCTAssertEqual(chrome.name, "Google Chrome")
        XCTAssertEqual(chrome.bundleID, "com.google.Chrome")
        XCTAssertEqual(chrome.mainPID, 20)
        XCTAssertEqual(chrome.pids, [20, 21])
        XCTAssertEqual(chrome.memoryBytes, 1200 << 20)
        XCTAssertEqual(chrome.cpuPercent, 5, accuracy: 0.001)

        let terminal = by["/System/Applications/Utilities/Terminal.app"]!
        XCTAssertEqual(terminal.pids, [10])
        XCTAssertEqual(terminal.hostedCommands, ["claude"], "shells don't count; vim's terminal isn't here")
        XCTAssertEqual(terminal.hostedCPUPercent, 40, accuracy: 0.001)

        XCTAssertEqual(by["cli:claude"]?.kind, .commandLine)
        XCTAssertEqual(by["/Library/Vendor/Updater.app"]?.kind, .background)
        XCTAssertEqual(by["/Library/Vendor/Updater.app"]?.name, "Updater")
        XCTAssertNil(by["/Library/Vendor/Updater.app"]?.mainPID)
        XCTAssertEqual(by["proc:trustd"]?.pids, [40, 41])
        XCTAssertEqual(by["proc:trustd"]?.kind, .background)
        XCTAssertEqual(by["pid:50"]?.kind, .menuBar)
        XCTAssertEqual(by["pid:50"]?.mainPID, 50)
    }

    // MARK: CPU averages

    func testCPUHistoryForgetsAppsThatAreGone() {
        var h = CPUHistory()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        func g(_ id: String, _ cpu: Double, hosted: Double = 0) -> AppGroup {
            AppGroup(id: id, kind: .app, name: id, bundleID: id, bundlePath: nil, mainPID: 1, pids: [1],
                     memoryBytes: 1, cpuPercent: cpu, hostedCommands: [], hostedCPUPercent: hosted)
        }
        XCTAssertEqual(h.record([g("a", 80), g("b", 10, hosted: 10)], now: t0), ["a": 80, "b": 20])
        XCTAssertEqual(h.record([g("a", 40), g("b", 40)], now: t0 + 15), ["a": 60, "b": 30])
        XCTAssertEqual(h.record([g("b", 0)], now: t0 + 30), ["b": 20], "a has quit")
        XCTAssertEqual(h.record([g("a", 6), g("b", 0)], now: t0 + 45)["a"], 6, "and starts over when it's back")
    }

    // MARK: Judging

    func testFeaturesWithTheHourWorkedOutOnceMatch() {
        let g = AppGroup(id: "a", kind: .app, name: "A", bundleID: "a", bundlePath: nil, mainPID: 1, pids: [1],
                         memoryBytes: 900 << 20, cpuPercent: 3, hostedCommands: [], hostedCPUPercent: 0)
        let stats = HabitStats(minutesSinceActive: 90, foregroundMinutesToday: 4, avgDailyMinutes14d: 12, daysUsed14d: 6,
                               launches7d: 3, timesKept: 2, timesQuit: 1, regrets: 1)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let saturday = Date(timeIntervalSince1970: 1_800_100_800) // 2027-01-16 12:00 UTC
        let slow = FeatureVector.make(group: g, stats: stats, cpuAverage: 7, playingAudio: true, now: saturday, calendar: utc)
        XCTAssertEqual(slow.hourOfDay, 12)
        XCTAssertEqual(slow.isWeekend, 1)
        XCTAssertEqual(FeatureVector.make(group: g, stats: stats, cpuAverage: 7, playingAudio: true, hourOfDay: 12, isWeekend: true), slow)
    }

    // MARK: Audio

    func testWarmingStartsTheReadThatPidsThenUses() {
        let started = DispatchSemaphore(value: 0)
        let monitor = AudioMonitor { started.signal(); usleep(200_000); return [7] }
        monitor.warm()
        XCTAssertEqual(started.wait(timeout: .now() + 30), .success, "warm starts a read without being waited on")
        XCTAssertEqual(monitor.pids(wait: 30), [7])
    }
}
