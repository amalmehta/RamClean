import Darwin
import Foundation

/// A build RamClean has stopped for now and owes a restart.
public struct PausedBuild: Codable, Equatable, Sendable {
    /// The driver's pid.
    public var pid: Int32
    /// When the driver started (seconds since 1970): the same pid with another start time is a
    /// different process, and the build is gone.
    public var startedAt: Double?
    public var tool: String
    /// Its project, else its tool, for messages.
    public var label: String
    /// Every process that was stopped: the driver first, then what it had started.
    public var pids: [Int32]
    public var pausedAt: Date

    public init(pid: Int32, startedAt: Double?, tool: String, label: String, pids: [Int32], pausedAt: Date) {
        self.pid = pid; self.startedAt = startedAt; self.tool = tool; self.label = label
        self.pids = pids; self.pausedAt = pausedAt
    }
}

/// Pausing the builds over the limit, and starting them again.
///
/// A paused build is stopped in place (SIGSTOP), not ended: it keeps its memory and carries on
/// from the same point when continued (SIGCONT). Nothing may stay stopped for good, so RamClean
/// continues them one at a time as the running builds finish, all at once when asked, when it
/// quits, and (from the saved list) the next time it opens after a crash.
public struct BuildPauser: Sendable {
    /// Sends a signal; true when it was delivered.
    public var send: @Sendable (Int32, Int32) -> Bool
    /// A process's start time, nil once it has gone.
    public var started: @Sendable (Int32) -> Double?

    public init(send: @escaping @Sendable (Int32, Int32) -> Bool = { kill($0, $1) == 0 },
                started: @escaping @Sendable (Int32) -> Double? = BuildLoad.startTime) {
        self.send = send; self.started = started
    }

    /// Stops a build: the driver first, so it can't start anything new, then what it had started.
    /// Nil when the driver has gone, or its pid now belongs to something else.
    public func pause(_ job: BuildJob, now: Date) -> PausedBuild? {
        guard let build = plan(job, now: now), send(job.pid, SIGSTOP) else { return nil }
        for pid in build.pids.dropFirst() { _ = send(pid, SIGSTOP) }
        return build
    }

    /// What `pause` would stop, without stopping it.
    func plan(_ job: BuildJob, now: Date) -> PausedBuild? {
        guard job.pid > 1, isSame(pid: job.pid, startedAt: job.startedAt) else { return nil }
        return PausedBuild(pid: job.pid, startedAt: job.startedAt, tool: job.tool, label: job.label,
                           pids: [job.pid] + job.pids.filter { $0 != job.pid && $0 > 1 }, pausedAt: now)
    }

    /// Continues everything that was stopped, children before the driver. Safe to call when the
    /// build has since ended: continuing a process that isn't stopped does nothing, so a pid
    /// that now belongs to something else is unharmed.
    public func resume(_ build: PausedBuild) {
        for pid in build.pids.reversed() where pid > 1 { _ = send(pid, SIGCONT) }
    }

    /// False once the driver has exited (its session ended it, or timed out waiting).
    public func isAlive(_ build: PausedBuild) -> Bool { isSame(pid: build.pid, startedAt: build.startedAt) }

    private func isSame(pid: Int32, startedAt: Double?) -> Bool {
        guard let now = started(pid) else { return false }
        return startedAt.map { abs($0 - now) < 0.001 } ?? true
    }
}

public enum BuildPause {
    public static func buttonLabel(_ count: Int) -> String { count == 1 ? "Pause 1 build" : "Pause \(count) builds" }

    /// The builds over the limit: everything but the `limit` that started first. The oldest are
    /// closest to finishing, so they keep going. A build whose start time couldn't be read counts
    /// as the newest.
    public static func extras(_ builds: [BuildJob], limit: Int) -> [BuildJob] {
        let oldestFirst = builds.sorted { ($0.startedAt ?? .infinity, $0.pid) < ($1.startedAt ?? .infinity, $1.pid) }
        return Array(oldestFirst.dropFirst(max(1, limit)))
    }

    /// What to continue on this check. Builds whose driver has gone are always included, so
    /// anything of theirs that is still stopped gets going again. While fewer than `limit`
    /// builds are working, so is one live build, the one that started first: one at a time, so
    /// the builds that just got room aren't crowded again at once.
    public static func toResume(_ paused: [PausedBuild], working: Int, limit: Int, isAlive: (PausedBuild) -> Bool) -> [PausedBuild] {
        var result = paused.filter { !isAlive($0) }
        if working < max(1, limit),
           let next = paused.filter(isAlive).min(by: { ($0.startedAt ?? .infinity, $0.pid) < ($1.startedAt ?? .infinity, $1.pid) }) {
            result.append(next)
        }
        return result
    }

    /// An app whose build is paused is in the middle of something, though the build uses no CPU:
    /// without this it would soon look idle and could be suggested, or quit by an automatic clean.
    public static func markBusy(_ busy: inout [String: ActiveWorkReason], groups: [AppGroup], tree: ProcessTree, paused: Set<Int32>) {
        guard !paused.isEmpty else { return }
        for g in groups where (g.kind == .app || g.kind == .menuBar) && busy[g.id] == nil {
            if tree.descendants(of: g.pids).contains(where: paused.contains) { busy[g.id] = .buildPaused }
        }
    }

    /// "Paused 3 builds" and which, for the notice that carries the Resume button.
    public static func pausedNotice(_ paused: [PausedBuild]) -> (title: String, body: String) {
        let names = BuildLoad.summary(paused.map { BuildJob(pid: $0.pid, tool: $0.label, cpuPercent: 0) })
        return (paused.count == 1 ? "Paused 1 build" : "Paused \(paused.count) builds",
                "\(names). RamClean starts \(paused.count == 1 ? "it" : "them") again, one at a time, as the other builds finish. "
                + "Anything waiting on a paused build waits too.")
    }

    /// Pauses `jobs`, remembering them before the first one is stopped: a crash in between then
    /// leaves builds on the list that were never stopped, which continuing doesn't harm, and never
    /// one that's stopped and forgotten. Nil, with nothing stopped, when the list can't be saved.
    public static func pause(_ jobs: [BuildJob], with pauser: BuildPauser, alreadyPaused: [PausedBuild], savedTo url: URL, now: Date) -> [PausedBuild]? {
        let planned = jobs.compactMap { pauser.plan($0, now: now) }
        guard !planned.isEmpty else { return [] }
        guard save(alreadyPaused + planned, to: url) else { return nil }
        let stopped = jobs.compactMap { pauser.pause($0, now: now) }
        if stopped.count < planned.count { save(alreadyPaused + stopped, to: url) }
        return stopped
    }

    // MARK: The saved list

    public static func load(from url: URL) -> [PausedBuild] {
        SafeFile.load([PausedBuild].self, from: url, decoder: JSONDecoder()) ?? []
    }

    /// An empty list removes the file. False when it couldn't be saved.
    @discardableResult
    public static func save(_ paused: [PausedBuild], to url: URL) -> Bool {
        if paused.isEmpty { try? FileManager.default.removeItem(at: url); return true }
        guard let data = try? JSONEncoder().encode(paused) else { return false }
        return SafeFile.replace(url, with: data)
    }
}
