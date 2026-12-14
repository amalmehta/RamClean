import AppKit
import XCTest
@testable import RamCleanCore
import RamCleanTraining

/// Times one round of the sampling RamClean does on every check.
/// Opt-in: RAMCLEAN_BENCH=1 swift test --filter SampleBenchmark
final class SampleBenchmark: XCTestCase {
    func testTimeSampling() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAMCLEAN_BENCH"] == "1")
        let procs = ProcessSampler(), system = SystemSampler()
        _ = procs.sample(); _ = system.sample()
        for _ in 0..<5 {
            let (p, tp) = Self.time { procs.sample() }
            let (_, ts) = Self.time { system.sample() }
            let (_, ta) = Self.time { AudioActivity.pidsPlayingAudio() }
            let (_, tg) = Self.time { AppGrouper.group(p, apps: []) }
            print(String(format: "BENCH processes %@ (%d), system %@, audio %@, grouping %@", tp, p.count, ts, ta, tg))
        }
    }

    /// Wall time and this thread's CPU time, as "wall ms / cpu ms": a call that mostly waits
    /// on another process (Core Audio's server) shows a small CPU number.
    static func time<T>(_ body: () -> T) -> (T, String) {
        let w = DispatchTime.now().uptimeNanoseconds, c = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let r = body()
        let wall = Double(DispatchTime.now().uptimeNanoseconds - w) / 1e6, cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - c) / 1e6
        return (r, String(format: "%.0f/%.0f ms", wall, cpu))
    }
}

/// Times judging every app with your real trained model (a copy of RamClean's data folder).
/// Opt-in: RAMCLEAN_BENCH=1 swift test --filter AssessBenchmark
final class AssessBenchmark: XCTestCase {
    func testTimeAssessing() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAMCLEAN_BENCH"] == "1")
        let fm = FileManager.default
        let real = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/RamClean")
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        for f in ["training.jsonl", "habits.json", "meta.json"] {
            try? fm.copyItem(at: real.appendingPathComponent(f), to: dir.appendingPathComponent(f))
        }
        let model = DeadweightModel(directory: dir), store = HabitStore(directory: dir)
        try XCTSkipUnless(Trainer.train(model).isTrained, "needs a trained model")
        let running = NSWorkspace.shared.runningApplications.map {
            RunningAppInfo(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? "",
                           bundlePath: $0.bundleURL?.path, isRegular: $0.activationPolicy == .regular)
        }
        let groups = AppGrouper.group(ProcessSampler().sample(), apps: running)
        let assessor = Assessor(prefs: Preferences(), frontmostKey: nil, selfBundleID: nil, audioPIDs: [], cpuAverages: [:], now: Date())
        for _ in 0..<3 {
            let t = Date()
            let result = assessor.assess(groups, stats: { store.stats(for: $0, now: Date()) }, score: { model.score($0) })
            print(String(format: "BENCH assess %.0f ms for %d groups (%d scored by the model)",
                         Date().timeIntervalSince(t) * 1000, groups.count, result.filter(\.usedModel).count))
        }
    }
}
