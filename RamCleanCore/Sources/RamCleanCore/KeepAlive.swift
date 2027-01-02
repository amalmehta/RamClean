import Darwin
import Foundation

// Shared by RamClean and the RamClean Keeper helper, which compiles this one file on its own
// (project.yml) so it never loads Core ML or anything else RamClean needs. Foundation only.

/// Why RamClean is about to exit, left in a file for the Keeper. No file means nobody asked for
/// it from RamClean itself (a crash, a kill, another app's quit request), so it's opened again.
public enum QuitIntent: String, Sendable {
    /// You chose Quit in RamClean: stay closed until you open it or log in again.
    case user
    /// Logging out, restarting or shutting down.
    case sessionEnding
}

public struct QuitMarker: Sendable {
    public let url: URL

    public init(directory: URL) { url = directory.appendingPathComponent("quit-intent") }

    /// Where RamClean keeps its data.
    public static var standard: QuitMarker {
        QuitMarker(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RamClean", isDirectory: true))
    }

    @discardableResult
    public func write(_ intent: QuitIntent) -> Bool {
        (try? Data(intent.rawValue.utf8).write(to: url, options: .atomic)) != nil
    }

    public func read() -> QuitIntent? {
        (try? String(contentsOf: url, encoding: .utf8))
            .flatMap { QuitIntent(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    public func clear() { try? FileManager.default.removeItem(at: url) }
}

/// What the Keeper does each time RamClean exits.
public struct RelaunchPolicy: Sendable {
    public enum Step: Equatable, Sendable {
        case stop
        case relaunch(after: TimeInterval)
    }

    /// An exit sooner than this after opening counts as failing to start.
    public static let healthyRun: TimeInterval = 60
    public static let firstDelay: TimeInterval = 2
    public static let longestDelay: TimeInterval = 300
    /// macOS ends the Keeper too when you really log out. Still here after this long means the
    /// logout was cancelled (an app had unsaved work, say), so RamClean should come back.
    public static let logoutGrace: TimeInterval = 60

    private var quickExits = 0

    public init() {}

    /// Reopens after 2 s. If RamClean keeps exiting soon after opening, waits twice as long each
    /// time, up to 5 minutes, so a copy that can't start doesn't flash in the Dock forever.
    public mutating func next(intent: QuitIntent?, ranFor: TimeInterval) -> Step {
        switch intent {
        case .user: return .stop
        case .sessionEnding:
            quickExits = 0
            return .relaunch(after: Self.logoutGrace)
        case nil:
            quickExits = ranFor >= Self.healthyRun ? 0 : quickExits + 1
            let doublings = Double(min(max(quickExits - 1, 0), 10))
            return .relaunch(after: min(Self.firstDelay * pow(2, doublings), Self.longestDelay))
        }
    }
}

public enum RunningCopy {
    /// Any copy counts, so a development build is watched rather than doubled up.
    public static func isRamClean(path: String) -> Bool { path.hasSuffix("/RamClean.app/Contents/MacOS/RamClean") }

    /// The pid of this user's running RamClean, if there is one.
    public static func pid(matching isMatch: (String) -> Bool = isRamClean) -> pid_t? {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 128)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0, isMatch(String(cString: path)) else { continue }
            var info = proc_bsdinfo()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid() else { continue }
            return pid
        }
        return nil
    }
}

/// Held by the one RamClean allowed to run: two copies would overwrite each other's habits.
/// The lock belongs to the process, so a crash can't leave it stuck.
public final class InstanceLock {
    private let fd: Int32

    /// Nil when another copy holds the lock. If the lock file can't be opened at all, this
    /// succeeds: not being able to check is no reason to refuse to run.
    public init?(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fd = open(directory.appendingPathComponent("running.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
            close(fd)
            return nil
        }
    }

    deinit { if fd >= 0 { close(fd) } }
}

// MARK: - Why RamClean closed

/// Waits for one process to exit and learns how: macOS gives the exit status to anyone allowed to
/// signal the process, not only to its parent. The watch stays in place between waits.
public final class ExitWatch {
    public enum Result: Equatable, Sendable {
        /// The status as `wait` gives it; nil when it had gone before the watch began.
        case exited(Int32?)
        case stillRunning
    }

    private let queue = kqueue()
    private var gone = false

    public init(pid: pid_t) {
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD),
                            fflags: UInt32(NOTE_EXIT) | UInt32(NOTE_EXITSTATUS), data: 0, udata: nil)
        if kevent(queue, &change, 1, nil, 0, nil) != 0 {
            gone = errno == ESRCH || kill(pid, 0) != 0 && errno == ESRCH
        }
    }

    deinit { close(queue) }

    /// Sleeps in the kernel until the process exits or `seconds` have passed.
    public func wait(_ seconds: TimeInterval) -> Result {
        if gone { return .exited(nil) }
        var event = kevent(), limit = timespec(tv_sec: Int(seconds), tv_nsec: Int((seconds - seconds.rounded(.down)) * 1e9))
        guard kevent(queue, nil, 0, &event, 1, &limit) > 0 else { return .stillRunning }
        gone = true
        return .exited(Int32(truncatingIfNeeded: event.data))
    }
}

/// How RamClean last closed when nobody chose Quit in it: written by the Keeper just before it opens
/// RamClean again, and moved into the Activity Log when RamClean starts.
public struct CloseReport: Codable, Equatable, Sendable {
    public var date: Date
    public var reason: String

    public init(date: Date, reason: String) { self.date = date; self.reason = reason }

    /// What the exit status says, in words.
    public static func describe(status: Int32?) -> String {
        guard let status else { return "macOS didn't say why" }
        let signal = status & 0x7f
        switch signal {
        case 0:
            let code = (status >> 8) & 0xff
            return code == 0 ? "It closed by itself" : "It closed by itself with error \(code)"
        case SIGILL, SIGTRAP, SIGABRT, SIGFPE, SIGBUS, SIGSEGV, SIGSYS: return "It crashed (signal \(signal))"
        case SIGKILL: return "It was force quit, or macOS ended it"
        default: return "Something ended it (signal \(signal))"
        }
    }

    private static func url(_ directory: URL) -> URL { directory.appendingPathComponent("last-close.json") }

    public func save(in directory: URL) {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.url(directory), options: .atomic) }
    }

    /// Reads the report and removes it, so it's told once.
    public static func take(from directory: URL) -> CloseReport? {
        let file = url(directory)
        guard let data = try? Data(contentsOf: file) else { return nil }
        try? FileManager.default.removeItem(at: file)
        return try? JSONDecoder().decode(CloseReport.self, from: data)
    }
}

/// Who asked RamClean to quit, left by RamClean as it closes when that wasn't you, in RamClean.
public struct QuitNote: Sendable {
    public let url: URL
    public init(directory: URL) { url = directory.appendingPathComponent("quit-note") }

    public func write(_ text: String) { try? Data(text.utf8).write(to: url, options: .atomic) }
    public func clear() { try? FileManager.default.removeItem(at: url) }
    public func take() -> String? {
        defer { clear() }
        return (try? String(contentsOf: url, encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Noticing a freeze

/// A sign of life from RamClean's main thread, about once a minute. Times are seconds the Mac has
/// been awake, which every process sees alike, so a Mac that slept doesn't look like a freeze.
public struct Heartbeat: Equatable, Sendable {
    public var pid: pid_t
    public var at: TimeInterval
    /// How often RamClean's timer fires at the moment.
    public var every: TimeInterval

    public init(pid: pid_t, at: TimeInterval, every: TimeInterval) { self.pid = pid; self.at = at; self.every = every }

    /// Written this often at most.
    public static let spacing: TimeInterval = 60

    private static func url(_ directory: URL) -> URL { directory.appendingPathComponent("heartbeat") }

    public func save(in directory: URL) {
        try? Data("\(pid) \(at) \(every)".utf8).write(to: Self.url(directory), options: .atomic)
    }

    public static func load(from directory: URL) -> Heartbeat? {
        guard let text = try? String(contentsOf: url(directory), encoding: .utf8) else { return nil }
        let parts = text.split(separator: " ")
        guard parts.count == 3, let pid = pid_t(parts[0]), let at = TimeInterval(parts[1]), let every = TimeInterval(parts[2]) else { return nil }
        return Heartbeat(pid: pid, at: at, every: every)
    }
}

/// Decides when a running RamClean has frozen and should be closed and opened again. Slow to decide
/// on purpose: a busy Mac makes everything late, and closing a healthy RamClean is worse than waiting.
public struct FreezePolicy: Sendable {
    /// Silent for this long...
    public static let silence: TimeInterval = 10 * 60
    /// ...or twice that on an overloaded Mac (this many things wanting each core).
    public static let overloadedLoad = 2.0
    /// How often the Keeper looks, and how soon it looks again before acting.
    public static let lookEvery: TimeInterval = 5 * 60
    public static let confirmAfter: TimeInterval = 60

    private var suspected = false

    public init() {}

    public var nextLook: TimeInterval { suspected ? Self.confirmAfter : Self.lookEvery }

    /// How long RamClean has been frozen, once two looks in a row say so. No sign of life at all, or
    /// one from another copy, says nothing. Nor does silence from a copy that's paused or in a debugger (`held`).
    public mutating func frozenFor(_ beat: Heartbeat?, pid: pid_t, held: Bool, loadPerCore: Double, uptime: TimeInterval) -> TimeInterval? {
        guard let beat, beat.pid == pid, !held else { suspected = false; return nil }
        let quiet = uptime - beat.at
        let limit = max(Self.silence, beat.every * 4) * (loadPerCore >= Self.overloadedLoad ? 2 : 1)
        guard quiet >= limit else { suspected = false; return nil }
        defer { suspected = true }
        return suspected ? quiet : nil
    }

    /// Stopped (SIGSTOP) or being debugged.
    public static func isHeld(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status == UInt32(SSTOP) || info.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0
    }
}

// MARK: - Opening RamClean on a slow Mac

public enum Opening {
    /// `open` hands the job to macOS and returns; on an overloaded Mac it may not.
    public static let openLimit: TimeInterval = 60
    /// An app can take minutes to appear on an overloaded Mac. Giving up sooner counted a slow start
    /// as another failure, and asked for it again.
    public static let appearLimit: TimeInterval = 3 * 60

    /// Runs a tool, ending it if it takes longer than `limit`. True when it finished by itself.
    @discardableResult
    public static func run(_ tool: String, _ arguments: [String], limit: TimeInterval) throws -> Bool {
        let task = Process(), done = DispatchSemaphore(value: 0)
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.terminationHandler = { _ in done.signal() }
        try task.run()
        if done.wait(timeout: .now() + limit) == .success { return true }
        task.terminate()
        return false
    }

    /// Asks `find` until it has an answer or `limit` seconds have passed.
    public static func wait<T>(_ limit: TimeInterval, every: TimeInterval = 0.5, for find: () -> T?) -> T? {
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            if let found = find() { return found }
            guard ProcessInfo.processInfo.systemUptime - start < limit else { return nil }
            Thread.sleep(forTimeInterval: every)
        }
    }
}
