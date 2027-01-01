import Foundation
import IOKit.pwr_mgt

/// Why an app is in the middle of something right now. A busy app is never suggested.
public enum ActiveWorkReason: Equatable, Sendable {
    /// A compiler, bundler or build driver in its process tree has been working.
    case building(tool: String)
    /// A build in its process tree is one RamClean paused: using no CPU, but not finished.
    case buildPaused
    /// Claude Code inside it is running commands or tools.
    case agentRunning
    case playingAudio
    /// It holds a sleep-prevention assertion; `name` is what it called the assertion.
    case preventingSleep(name: String)

    public var text: String {
        switch self {
        case .building(let tool): return "Building (\(tool))"
        case .buildPaused: return "Build paused by RamClean"
        case .agentRunning: return "Claude Code is running tasks"
        case .playingAudio: return "Playing audio"
        case .preventingSleep: return "Keeping the Mac awake"
        }
    }

    /// The longer version, for a tooltip.
    public var detail: String {
        switch self {
        case .building(let tool): return "\(tool) is working in its process tree."
        case .buildPaused: return "RamClean paused a build here because too many were running together. It starts again as the others finish."
        case .agentRunning: return "A Claude Code session inside it has busy child processes."
        case .playingAudio: return "It's sending sound to an output device."
        case .preventingSleep(let name): return name.isEmpty ? "It's stopping the Mac from sleeping." : "It's stopping the Mac from sleeping (\(name))."
        }
    }
}

/// Decides, from one sample, which apps are busy. Pure, so it can be tested with made-up
/// process trees and `pmset` output.
public enum ActiveWork {
    public struct Limits: Sendable {
        /// A build tool counts as working at this CPU (% of one core) or above.
        public var buildCPU: Double = 10
        /// Claude Code counts as running tasks when a child of it is at this CPU or above.
        public var agentChildCPU: Double = 3
        public init() {}
    }

    /// Compilers, bundlers and build drivers. Matched against the process name.
    public static let buildTools: Set<String> = [
        "clang", "clang++", "cc", "c++", "gcc", "g++", "ld", "ld64", "ld-prime",
        "swift-frontend", "swiftc", "swift-build", "swift-driver", "swift", "xcodebuild",
        "XCBBuildService", "SWBBuildService", "ibtool", "ibtoold", "actool",
        "cargo", "rustc", "go", "make", "gmake", "ninja", "cmake", "bazel", "javac", "kotlinc",
        "node", "npm", "npx", "pnpm", "yarn", "bun", "deno", "tsc", "esbuild",
        "docker",
    ]
    /// Build clients whose work happens elsewhere (in Docker's VM), so they're busy just by
    /// running: `docker build` hands off to the buildx plugin, which sits idle while it waits.
    public static let remoteBuildTools: Set<String> = ["docker-buildx", "buildctl"]
    public static let agentNames: Set<String> = ["claude", "claude-code"]

    /// Busy apps by group id. Only Dock and menu bar apps are checked: everything else is
    /// never suggested anyway. `audioPIDs` is Core Audio's list; audio assertions add to it.
    public static func detect(groups: [AppGroup], processes: [ProcessSnapshot], assertions: [PowerAssertion],
                              audioPIDs: Set<Int32>, limits: Limits = Limits()) -> [String: ActiveWorkReason] {
        detect(groups: groups, tree: ProcessTree(processes), assertions: assertions, audioPIDs: audioPIDs, limits: limits)
    }

    public static func detect(groups: [AppGroup], tree: ProcessTree, assertions: [PowerAssertion],
                              audioPIDs: Set<Int32>, limits: Limits = Limits()) -> [String: ActiveWorkReason] {
        var audio = audioPIDs
        var sleep: [Int32: String] = [:]
        for a in assertions {
            if a.isAudioOutput { audio.insert(a.pid) } else if a.preventsSleep, sleep[a.pid] == nil { sleep[a.pid] = a.name }
        }

        var result: [String: ActiveWorkReason] = [:]
        for g in groups where g.kind == .app || g.kind == .menuBar {
            if let r = reason(pids: tree.descendants(of: g.pids), tree: tree, audio: audio, sleep: sleep, limits: limits) {
                result[g.id] = r
            }
        }
        return result
    }

    /// Checked in order of how sure a sign it is: a build, an agent at work, sound, a sleep assertion.
    static func reason(pids: [Int32], tree: ProcessTree,
                       audio: Set<Int32>, sleep: [Int32: String], limits: Limits) -> ActiveWorkReason? {
        let procs = pids.compactMap { tree.index($0).map { tree.processes[$0] } }
        if let remote = procs.first(where: { remoteBuildTools.contains($0.name) }) {
            return .building(tool: remote.name)
        }
        if let busiest = procs.filter({ buildTools.contains($0.name) && $0.cpuPercent >= limits.buildCPU })
            .max(by: { $0.cpuPercent < $1.cpuPercent }) {
            return .building(tool: busiest.name)
        }
        for agent in procs where isAgent(agent) {
            let below = tree.descendants(of: [agent.pid]).dropFirst()
            if below.contains(where: { (tree.index($0).map { tree.processes[$0].cpuPercent } ?? 0) >= limits.agentChildCPU }) { return .agentRunning }
        }
        if pids.contains(where: audio.contains) { return .playingAudio }
        if let pid = pids.first(where: { sleep[$0] != nil }) { return .preventingSleep(name: sleep[pid]!) }
        return nil
    }

    private static let agentPaths = agentNames.map { "/" + $0 }

    static func isAgent(_ p: ProcessSnapshot) -> Bool {
        agentNames.contains(p.name) || agentPaths.contains { p.path.hasSuffix($0) }
    }
}

/// Remembers busy apps for a little while: compilers come and go between samples, and a song
/// has gaps, so one quiet sample shouldn't make an app look idle. Used only on the sampling queue,
/// which is what makes it safe to hand there.
public final class ActiveWorkTracker: @unchecked Sendable {
    public var linger: TimeInterval
    public var limits: ActiveWork.Limits
    private var last: [String: (reason: ActiveWorkReason, at: Date)] = [:]

    public init(linger: TimeInterval = 120, limits: ActiveWork.Limits = .init()) {
        self.linger = linger; self.limits = limits
    }

    public func update(groups: [AppGroup], processes: [ProcessSnapshot], assertions: [PowerAssertion],
                       audioPIDs: Set<Int32>, now: Date) -> [String: ActiveWorkReason] {
        update(groups: groups, tree: ProcessTree(processes), assertions: assertions, audioPIDs: audioPIDs, now: now)
    }

    public func update(groups: [AppGroup], tree: ProcessTree, assertions: [PowerAssertion],
                       audioPIDs: Set<Int32>, now: Date) -> [String: ActiveWorkReason] {
        let found = ActiveWork.detect(groups: groups, tree: tree, assertions: assertions,
                                      audioPIDs: audioPIDs, limits: limits)
        for (id, r) in found { last[id] = (r, now) }
        // Only apps that were busy but aren't now need looking up, usually none or a few.
        let quiet = last.keys.filter { found[$0] == nil }
        if !quiet.isEmpty {
            let gone = Set(quiet).subtracting(groups.lazy.map(\.id))
            for id in quiet where gone.contains(id) || now.timeIntervalSince(last[id]!.at) >= linger { last[id] = nil }
        }
        return last.mapValues(\.reason)
    }
}

/// One power assertion, as `pmset -g assertions` lists it under "Listed by owning process".
public struct PowerAssertion: Equatable, Sendable {
    public var ownerPID: Int32
    public var ownerName: String
    public var type: String
    public var name: String
    /// coreaudiod and WebKit hold assertions for another process and say which.
    public var createdForPID: Int32?
    public var resources: [String]

    public init(ownerPID: Int32, ownerName: String, type: String, name: String, createdForPID: Int32? = nil, resources: [String] = []) {
        self.ownerPID = ownerPID; self.ownerName = ownerName; self.type = type; self.name = name
        self.createdForPID = createdForPID; self.resources = resources
    }

    /// The process the assertion is really for.
    public var pid: Int32 { createdForPID ?? ownerPID }

    public static let sleepTypes: Set<String> = [
        "PreventUserIdleSystemSleep", "PreventUserIdleDisplaySleep", "PreventSystemSleep",
        "NoIdleSleepAssertion", "NoDisplaySleepAssertion",
    ]
    public var preventsSleep: Bool { Self.sleepTypes.contains(type) }
    public var isAudioOutput: Bool {
        resources.contains("audio-out") || (name.hasPrefix("com.apple.audio.") && name.contains(".context."))
    }
}

/// Reads the assertions once a minute rather than on every check. That's safe because a busy app
/// counts as busy for two minutes (`ActiveWorkTracker.linger`), and RamClean asks again
/// (`BusyNow`) right before it suggests or automatically quits an app.
public final class AssertionCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: (list: [PowerAssertion], at: Date)?
    private let interval: TimeInterval
    private let source: () -> [PowerAssertion]
    private var refreshing = false
    private let queue = DispatchQueue(label: "RamClean.assertions", qos: .utility)

    public init(interval: TimeInterval = 60, source: @escaping () -> [PowerAssertion] = PowerAssertions.read) {
        self.interval = interval; self.source = source
    }

    public func read(now: Date) -> [PowerAssertion] {
        lock.lock(); defer { lock.unlock() }
        // A second's slack, so a once-a-minute check that fires a little early still reads.
        if let c = cached, case let age = now.timeIntervalSince(c.at), age >= 0, age < interval - 1 { return c.list }
        let list = source()
        cached = (list, now)
        return list
    }

    /// The list as last read, without waiting: when it's due, a fresh read starts on another
    /// queue and a later call gets it. Empty until the first read comes back.
    ///
    /// Why: on a Mac working flat out the power manager can take minutes to answer, and a check
    /// that waited for it checked nothing else meanwhile (2026-12-31). A list that's a little old
    /// is safe for the reasons above; `read(now:)` is for callers that must have a fresh one.
    public func latest(now: Date) -> [PowerAssertion] {
        lock.lock(); defer { lock.unlock() }
        if let c = cached, case let age = now.timeIntervalSince(c.at), age >= 0, age < interval - 1 { return c.list }
        if !refreshing {
            refreshing = true
            queue.async { [self] in
                let list = source()
                lock.lock(); cached = (list, now); refreshing = false; lock.unlock()
            }
        }
        return cached?.list ?? []
    }

    /// The next read asks again. The old list is kept for `latest` until the new one arrives.
    public func invalidate() {
        lock.lock(); if let c = cached { cached = (c.list, .distantPast) }; lock.unlock()
    }
}

/// A fresh look at one app, just before acting on it without being asked.
public enum BusyNow {
    /// `audio` is nil when Core Audio didn't answer. Then it counts as busy: better to ask later
    /// than to quit something that's playing.
    public static func isBusy(pids: [Int32], assertions: [PowerAssertion] = PowerAssertions.read(),
                              audio: Set<Int32>?) -> Bool {
        guard let audio else { return true }
        let mine = Set(pids)
        return !mine.isDisjoint(with: audio) || assertions.contains { mine.contains($0.pid) && ($0.preventsSleep || $0.isAudioOutput) }
    }
}

public enum PowerAssertions {
    /// Asks the power manager directly for every assertion, by owning process: the same list
    /// `pmset -g assertions` prints, without starting pmset and parsing its text on every check
    /// (5,760 launches a day at a 15-second check).
    public static func read() -> [PowerAssertion] {
        var out: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&out) == kIOReturnSuccess, let byPID = out?.takeRetainedValue() else { return [] }
        return from(byPID: byPID as NSDictionary)
    }

    /// Turns `IOPMCopyAssertionsByProcess`'s dictionary (owner PID → list of assertions) into
    /// assertions. Keys checked against pmset's output on macOS 26: "Created for PID" is
    /// `AssertionOnBehalfOfPID`, "Resources" is `ResourcesUsed`.
    public static func from(byPID: NSDictionary) -> [PowerAssertion] {
        var result: [PowerAssertion] = []
        for case let (pid as NSNumber, list as [NSDictionary]) in byPID {
            for d in list {
                guard let type = d["AssertType"] as? String else { continue }
                result.append(PowerAssertion(
                    ownerPID: (d["AssertPID"] as? NSNumber)?.int32Value ?? pid.int32Value,
                    ownerName: d["Process Name"] as? String ?? "",
                    type: type,
                    name: d["AssertName"] as? String ?? "",
                    createdForPID: (d["AssertionOnBehalfOfPID"] as? NSNumber)?.int32Value,
                    resources: d["ResourcesUsed"] as? [String] ?? []))
            }
        }
        return result.sorted { ($0.ownerPID, $0.name) < ($1.ownerPID, $1.name) }
    }

    /// The old way, kept for comparison and tests: runs `pmset -g assertions`, giving up after
    /// two seconds so a stuck pmset can't stall sampling.
    public static func readWithPmset(timeout: TimeInterval = 2) -> [PowerAssertion] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["-g", "assertions"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        var data = Data()
        do { try task.run() } catch { return [] }
        DispatchQueue.global(qos: .utility).async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            return []
        }
        task.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self))
    }

    /// Reads the "Listed by owning process" section. Each assertion is a line like
    /// `   pid 79712(Claude): [0x…] 46:51:34 NoIdleSleepAssertion named: "Electron"`,
    /// optionally followed by tab-indented lines such as `Created for PID: 1567.` and
    /// `Resources: audio-out BuiltInSpeakerDevice`.
    public static func parse(_ text: String) -> [PowerAssertion] {
        var result: [PowerAssertion] = []
        var inSection = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if raw.hasPrefix("Listed by owning process") { inSection = true; continue }
            guard inSection else { continue }
            guard raw.first == " " || raw.first == "\t" else { inSection = false; continue }
            let line = raw.drop { $0 == " " || $0 == "\t" }
            if line.hasPrefix("pid ") {
                if let a = owner(line) { result.append(a) }
            } else if !result.isEmpty, line.hasPrefix("Created for PID:") {
                let digits = line.dropFirst("Created for PID:".count).drop { $0 == " " }.prefix { $0.isNumber }
                result[result.count - 1].createdForPID = Int32(digits)
            } else if !result.isEmpty, line.hasPrefix("Resources:") {
                result[result.count - 1].resources = line.dropFirst("Resources:".count).split(separator: " ").map(String.init)
            }
        }
        return result
    }

    static func owner(_ line: Substring) -> PowerAssertion? {
        guard let open = line.firstIndex(of: "("),
              let pid = Int32(line[line.index(line.startIndex, offsetBy: 4)..<open]),
              let close = line.range(of: "): ["),
              let bracket = line[close.upperBound...].firstIndex(of: "]") else { return nil }
        let ownerName = String(line[line.index(after: open)..<close.lowerBound])
        // After the id: duration, type, then `named: "…"`.
        let fields = line[line.index(after: bracket)...].split(separator: " ", maxSplits: 2)
        guard fields.count >= 2 else { return nil }
        var name = ""
        if let named = line.range(of: "named: \"") {
            let tail = line[named.upperBound...]
            name = String(tail[..<(tail.lastIndex(of: "\"") ?? tail.endIndex)])
        }
        return PowerAssertion(ownerPID: pid, ownerName: ownerName, type: String(fields[1]), name: name)
    }
}
