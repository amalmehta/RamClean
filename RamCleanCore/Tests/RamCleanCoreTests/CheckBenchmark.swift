import AppKit
import XCTest
@testable import RamCleanCore

/// Times each stage of one check, as the app runs them, on this Mac's real processes: the part on
/// the sampling queue (reading, grouping, the busy check) and the part on the main thread
/// (listing running apps, judging). Averages over many rounds, in microseconds of CPU.
/// Opt-in: RAMCLEAN_BENCH=1 swift test --filter CheckBenchmark
final class CheckBenchmark: XCTestCase {
    func testTimeEachStage() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAMCLEAN_BENCH"] == "1")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = HabitStore(directory: dir), sampler = ProcessSampler(), tracker = ActiveWorkTracker()
        var history = CPUHistory(), growth = MemoryGrowth()
        var totals: [(String, Double)] = []
        func time<T>(_ name: String, _ body: () -> T) -> T {
            let c = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let r = body()
            let us = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c) / 1000
            if let i = totals.firstIndex(where: { $0.0 == name }) { totals[i].1 += us } else { totals.append((name, us)) }
            return r
        }
        _ = sampler.sample()
        let rounds = 40
        var processes = 0, groupCount = 0
        for _ in 0..<rounds {
            let now = Date()
            let apps = time("list running apps: ask AppKit") { NSWorkspace.shared.runningApplications }
            // What the app's RunningAppList asks of each app it already knows.
            time("list running apps: Dock icon") { _ = apps.map { ($0.processIdentifier, $0.activationPolicy == .regular) } }
            let running = time("list running apps: all details (before)") {
                apps.map {
                    RunningAppInfo(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? "",
                                   bundlePath: $0.bundleURL?.path, isRegular: $0.activationPolicy == .regular)
                }
            }
            let procs = time("read processes") { sampler.sample() }
            let tree = time("build tree") { ProcessTree(procs) }
            let groups = time("group") { AppGrouper.group(tree, apps: running) }
            let busy = time("busy check") { tracker.update(groups: groups, tree: tree, assertions: [], audioPIDs: [], now: now) }
            let averages = time("cpu averages") { history.record(groups, now: now) }
            let assessor = Assessor(prefs: Preferences(), frontmostKey: nil, selfBundleID: nil, audioPIDs: [],
                                    activeWork: busy, cpuAverages: averages, now: now)
            let days = store.recentDays(now)
            _ = time("judge") { assessor.assess(groups, stats: { store.stats(for: $0, now: now, days: days) },
                                                 score: { (HeuristicScorer.score($0), false) }) }
            time("memory growth") {
                growth.record(groups, now: now)
                _ = groups.compactMap { growth.growth(of: $0, now: now) }
            }
            processes = procs.count; groupCount = groups.count
        }
        let sum = totals.filter { !$0.0.contains("(before)") }.reduce(0) { $0 + $1.1 } / Double(rounds)
        print(String(format: "BENCH check: %d processes, %d groups, %.0f µs CPU in all", processes, groupCount, sum))
        for (name, us) in totals { print(String(format: "BENCH   %@ %.0f µs", name, us / Double(rounds))) }
    }
}
