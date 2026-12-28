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
