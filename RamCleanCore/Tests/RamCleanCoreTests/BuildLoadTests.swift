import XCTest
@testable import RamCleanCore

/// Counting builds that run together, and the alert that names them.
final class BuildLoadTests: XCTestCase {
    func proc(_ pid: Int32, _ ppid: Int32, _ name: String, cpu: Double = 0) -> ProcessSnapshot {
        ProcessSnapshot(pid: pid, ppid: ppid, name: name, path: "/usr/bin/\(name)", footprintBytes: 50 << 20, cpuPercent: cpu)
    }
    func builds(_ processes: [ProcessSnapshot]) -> [BuildJob] { BuildLoad.builds(in: ProcessTree(processes)) }
    func snap(cpu: Double) -> SystemSnapshot { SystemSnapshot(totalMemory: 32 << 30, usedMemory: 16 << 30, cpuPercent: cpu) }

    func testOneBuildIsItsDriverAndEverythingUnderIt() {
        // xcodebuild starts the build service, which starts the compilers: one build, not four.
        let found = builds([
            proc(10, 1, "zsh"),
            proc(11, 10, "xcodebuild", cpu: 20),
            proc(12, 11, "SWBBuildService", cpu: 30),
            proc(13, 12, "swift-frontend", cpu: 90),
            proc(14, 12, "swift-frontend", cpu: 60),
        ])
        XCTAssertEqual(found, [BuildJob(pid: 11, tool: "xcodebuild", cpuPercent: 200, pids: [11, 12, 13, 14])])
    }

    func testSeparateBuildsAreCountedBusiestFirst() {
        let found = builds([
            proc(20, 1, "swift-build", cpu: 5), proc(21, 20, "swift-frontend", cpu: 40),
            proc(30, 1, "cargo", cpu: 2), proc(31, 30, "rustc", cpu: 150),
            proc(40, 1, "make"), proc(41, 40, "cargo", cpu: 1), proc(42, 41, "rustc", cpu: 70),
        ])
        XCTAssertEqual(found.map(\.pid), [30, 40, 20])
        XCTAssertEqual(found.map(\.tool), ["cargo", "make", "swift-build"])
    }

    func testIdleDriversAndLoneCompilersDontCount() {
        // Xcode's build service sits idle between builds; a driver can wait on another's lock;
        // a compiler with no driver above it (an editor checking a file) isn't a build.
        XCTAssertEqual(builds([
            proc(50, 1, "SWBBuildService", cpu: 0.5),
            proc(60, 1, "swift-build", cpu: 1),
            proc(70, 1, "swift-frontend", cpu: 95),
            proc(80, 1, "node", cpu: 300),
        ]), [])
    }

    func testParentLoopFromRecycledPidEnds() {
        XCTAssertEqual(builds([proc(90, 91, "zsh"), proc(91, 90, "zsh"), proc(92, 91, "ninja", cpu: 50)]).map(\.pid), [92])
    }

    func testProjectNameComesFromTheFolder() {
        XCTAssertEqual(BuildLoad.projectName("/Users/a/code/RamClean"), "RamClean")
        XCTAssertEqual(BuildLoad.projectName("/Users/a/code/Ridge Run/"), "Ridge Run")
        // A Claude Code worktree is named after the project it was made from.
        XCTAssertEqual(BuildLoad.projectName("/Users/a/code/SparkForge/.claude/worktrees/priceless-hertz-70383b"), "SparkForge")
        XCTAssertEqual(BuildLoad.projectName("/Users/a/code/SparkForge/.claude/worktrees/x/iOS"), "SparkForge")
        XCTAssertNil(BuildLoad.projectName("/"))
        XCTAssertNil(BuildLoad.projectName(NSHomeDirectory()))
    }

    func testLabelFallsBackToTheTool() {
        XCTAssertEqual(BuildJob(pid: 1, tool: "cargo", cpuPercent: 50, directory: "/tmp/demo").label, "demo")
        XCTAssertEqual(BuildJob(pid: 1, tool: "SWBBuildService", cpuPercent: 50, directory: "/").label, "SWBBuildService")
        XCTAssertEqual(BuildJob(pid: 1, tool: "cargo", cpuPercent: 50).label, "cargo")
    }

    func testDetailsAreReadOnlyForBuildsWithoutThem() {
        var asked: [Int32] = [], timed: [Int32] = []
        let filled = BuildLoad.withDetails([
            BuildJob(pid: 1, tool: "cargo", cpuPercent: 50, directory: "/tmp/known", startedAt: 100),
            BuildJob(pid: 2, tool: "make", cpuPercent: 50),
            BuildJob(pid: 3, tool: "ninja", cpuPercent: 50),
        ], directory: { pid in asked.append(pid); return pid == 2 ? "/tmp/found" : nil },
           started: { pid in timed.append(pid); return pid == 3 ? 300 : nil })
        XCTAssertEqual(asked, [2, 3])
        XCTAssertEqual(timed, [2, 3])
        XCTAssertEqual(filled.map(\.label), ["known", "found", "ninja"])
        XCTAssertEqual(filled.map(\.startedAt), [100, nil, 300])
    }

    func testStartTimeOfThisProcess() throws {
        let started = try XCTUnwrap(BuildLoad.startTime(of: getpid()))
        XCTAssertLessThanOrEqual(started, Date().timeIntervalSince1970)
        XCTAssertGreaterThan(started, Date().timeIntervalSince1970 - 86_400)
        XCTAssertNil(BuildLoad.startTime(of: -5))
    }

    func testWorkingDirectoryOfThisProcess() {
        XCTAssertEqual(BuildLoad.workingDirectory(of: getpid()).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path)
        XCTAssertNil(BuildLoad.workingDirectory(of: -5))
    }

    func testSummaryGroupsByProjectAndCountsTheRest() {
        func job(_ dir: String) -> BuildJob { BuildJob(pid: 1, tool: "xcodebuild", cpuPercent: 50, directory: dir) }
        let jobs = ["/c/SparkForge", "/c/RamClean", "/c/SparkForge", "/c/Ridge Run", "/c/SparkForge", "/c/RamClean"].map(job)
        XCTAssertEqual(BuildLoad.summary(jobs), "SparkForge ×3, RamClean ×2, Ridge Run")
        XCTAssertEqual(BuildLoad.summary(jobs + ["/c/A", "/c/B", "/c/B"].map(job), limit: 3), "SparkForge ×3, B ×2, RamClean ×2, 2 more")
    }

    func testAlertNamesTheBuildsOnlyOverTheLimit() {
        func job(_ pid: Int32, _ dir: String) -> BuildJob { BuildJob(pid: pid, tool: "xcodebuild", cpuPercent: 200, directory: dir) }
        let four = [job(1, "/c/SparkForge"), job(2, "/c/SparkForge"), job(3, "/c/RamClean"), job(4, "/c/Ridge Run")]
        XCTAssertNil(AlertRecommender.tooManyBuilds(snap(cpu: 99), Array(four.prefix(3)), limit: 3))
        let alert = AlertRecommender.tooManyBuilds(snap(cpu: 99), four, limit: 3)
        XCTAssertEqual(alert?.resource, .cpu)
        XCTAssertEqual(alert?.title, "Too many builds at once")
        XCTAssertEqual(alert?.body, "4 builds are running together (SparkForge ×2, RamClean, Ridge Run) and CPU is at 99%. "
            + "They share the same cores, so each one slows the others. "
            + "Pause the newest one and RamClean starts it again, one at a time, as the others finish.")
        XCTAssertEqual(alert?.action, AlertAction(kind: .pauseBuilds, target: "", label: "Pause 1 build"))
        let two = AlertRecommender.tooManyBuilds(snap(cpu: 99), four, limit: 2)
        XCTAssertEqual(two?.action?.label, "Pause 2 builds")
        XCTAssertTrue(two?.body.hasSuffix("Pause the newest 2 and RamClean starts them again, one at a time, as the others finish.") ?? false)
        // A limit of 0 from a bad saved setting still means "more than one".
        XCTAssertNil(AlertRecommender.tooManyBuilds(snap(cpu: 99), [four[0]], limit: 0))
        XCTAssertNotNil(AlertRecommender.tooManyBuilds(snap(cpu: 99), Array(four.prefix(2)), limit: 0))
    }

    func testCPUAlertFallsBackToAppsAtOrUnderTheLimit() {
        let job = BuildJob(pid: 1, tool: "cargo", cpuPercent: 300, directory: "/c/demo")
        XCTAssertEqual(AlertRecommender.cpu(snap(cpu: 99), [], builds: [job], buildLimit: 3), AlertRecommender.cpu(snap(cpu: 99), []))
        XCTAssertEqual(AlertRecommender.cpu(snap(cpu: 99), [], builds: [job, job], buildLimit: 1).title, "Too many builds at once")
    }

    func testLimitSettingDefaultsAndSurvivesOlderSavedSettings() throws {
        XCTAssertEqual(Preferences().maxBuildsAtOnce, 3)
        let old = try JSONDecoder().decode(Preferences.self, from: Data(#"{"cpuAlertPercent": 90}"#.utf8))
        XCTAssertEqual(old.maxBuildsAtOnce, 3)
        var p = Preferences(); p.maxBuildsAtOnce = 6
        XCTAssertEqual(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(p)).maxBuildsAtOnce, 6)
    }
}
