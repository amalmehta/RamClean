import Foundation

/// What the app layer knows about a running app (from NSRunningApplication),
/// kept as a plain struct so grouping is testable without AppKit.
public struct RunningAppInfo: Sendable, Equatable {
    public var pid: Int32
    public var bundleID: String?
    public var name: String
    public var bundlePath: String?
    /// Regular = has a Dock icon. Accessory/background apps are menu bar utilities and agents.
    public var isRegular: Bool

    public init(pid: Int32, bundleID: String?, name: String, bundlePath: String?, isRegular: Bool) {
        self.pid = pid; self.bundleID = bundleID; self.name = name; self.bundlePath = bundlePath; self.isRegular = isRegular
    }
}

public enum GroupKind: String, Codable, Sendable {
    case app            // Dock app — the only kind RamClean suggests quitting
    case menuBar        // accessory / background-only app
    case commandLine    // a process started from a terminal
    case background     // anything else this user owns (agents, helpers launchd restarts)
}

/// An app together with all its helper processes (e.g. Chrome + every "Google Chrome Helper").
public struct AppGroup: Identifiable, Sendable, Equatable {
    public var id: String
    public var kind: GroupKind
    public var name: String
    public var bundleID: String?
    public var bundlePath: String?
    public var mainPID: Int32?
    public var pids: [Int32]
    public var memoryBytes: UInt64
    public var cpuPercent: Double
    /// Non-shell commands running in terminal sessions inside this app (e.g. "claude" in Terminal).
    public var hostedCommands: [String]
    public var hostedCPUPercent: Double

    /// The key habits and training examples are stored under.
    public var habitKey: String { AppKey.key(bundleID: bundleID, bundlePath: bundlePath) ?? id }
    public var memoryMB: Double { Double(memoryBytes) / 1_048_576 }
}

/// How RamClean names and files an app. Most apps go by their bundle ID, but a framework's
/// stock runtime gives every app built on it the same one (each `electron .` run of a project
/// is "com.github.Electron"), so those go by where they live instead.
public enum AppKey {
    public static let sharedBundleIDs: Set<String> = ["com.github.Electron", "org.nwjs.nwjs"]

    public static func key(bundleID: String?, bundlePath: String?) -> String? {
        if let id = bundleID, !sharedBundleIDs.contains(id) { return id }
        return bundlePath ?? bundleID
    }

    /// The project a dev runtime was started from: the folder holding its `node_modules`.
    public static func project(bundlePath: String?) -> String? {
        guard let p = bundlePath, let r = p.range(of: "/node_modules/") else { return nil }
        let folder = (String(p[..<r.lowerBound]) as NSString).lastPathComponent.trimmingCharacters(in: .whitespaces)
        return folder.isEmpty ? nil : folder
    }

    /// "Electron (trip_planner)" for a dev runtime, so two projects don't look like one app.
    public static func name(_ name: String, bundleID: String?, bundlePath: String?) -> String {
        guard bundleID.map(sharedBundleIDs.contains) ?? true, let project = project(bundlePath: bundlePath) else { return name }
        return "\(name) (\(project))"
    }
}

public enum AppGrouper {
    public static let shells: Set<String> = [
        "zsh", "-zsh", "bash", "-bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu",
        "login", "tmux", "screen", "ssh-agent",
    ]

    /// The outermost `.app` bundle a binary lives in, so helpers nested inside
    /// `Foo.app/Contents/Frameworks/Foo Helper.app` still group under Foo.app.
    /// Searches the path's bytes: Foundation's `range(of:)` was most of the grouping time
    /// with a thousand processes to sort on every check.
    public static func bundlePath(for path: String) -> String? {
        var path = path
        let outer: String? = path.withUTF8 { b in
            guard b.count >= 5 else { return nil }
            for i in 0...(b.count - 5) where b[i] == 0x2E && b[i + 1] == 0x61 && b[i + 2] == 0x70 && b[i + 3] == 0x70 && b[i + 4] == 0x2F {
                return String(decoding: UnsafeBufferPointer(rebasing: b[..<(i + 4)]), as: UTF8.self) // ".app/" → keep ".app"
            }
            return nil
        }
        return outer ?? (path.hasSuffix(".app") ? path : nil)
    }

    public static func group(_ processes: [ProcessSnapshot], apps: [RunningAppInfo]) -> [AppGroup] {
        group(ProcessTree(processes), apps: apps)
    }

    public static func group(_ tree: ProcessTree, apps: [RunningAppInfo]) -> [AppGroup] {
        let processes = tree.processes
        var appByPID: [Int32: RunningAppInfo] = [:]
        var appByPath: [String: RunningAppInfo] = [:]
        for app in apps {
            appByPID[app.pid] = app
            if let p = app.bundlePath, appByPath[p] == nil || app.isRegular { appByPath[p] = app }
        }

        // Each process is filed with one dictionary lookup, and a group's id is only built when the
        // group is new: looking the group up four times by a freshly built "proc:name" string, and
        // finding every process's bundle again, was about half the grouping time (5.5 → 3.0 ms for
        // 930 processes, back to back, 2026-12-31).
        var groups: [AppGroup] = []
        var byPath: [String: Int] = [:], byName: [String: Int] = [:], byCommand: [String: Int] = [:]
        var groupOfProcess = [Int](repeating: 0, count: processes.count)

        for (i, proc) in processes.enumerated() {
            let bundle = proc.bundlePath
            var kind: GroupKind
            var info: RunningAppInfo?
            let found: Int?
            // Where a new group is filed: 0 by path (or "pid:…"), 1 by command name, 2 by process name.
            let filedBy: Int
            var key: String?
            if let app = appByPID[proc.pid] {
                let k = app.bundlePath ?? "pid:\(proc.pid)"
                key = k; info = app; kind = app.isRegular ? .app : .menuBar
                found = byPath[k]; filedBy = 0
            } else if let bundle, let app = appByPath[bundle] {
                info = app; kind = app.isRegular ? .app : .menuBar
                found = byPath[bundle]; filedBy = 0
            } else if proc.hasTTY {
                kind = .commandLine
                found = byCommand[proc.name]; filedBy = 1
            } else if let bundle {
                kind = .background
                found = byPath[bundle]; filedBy = 0
            } else {
                kind = .background
                found = byName[proc.name]; filedBy = 2
            }

            let g: Int
            if let found {
                g = found
            } else {
                g = groups.count
                let id: String
                switch filedBy {
                case 0: id = key ?? bundle!; byPath[id] = g
                case 1: id = "cli:\(proc.name)"; byCommand[proc.name] = g
                default: id = "proc:\(proc.name)"; byName[proc.name] = g
                }
                groups.append(AppGroup(
                    id: id, kind: kind,
                    name: AppKey.name(info?.name ?? (bundle.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? proc.name),
                                      bundleID: info?.bundleID, bundlePath: info?.bundlePath ?? bundle),
                    bundleID: info?.bundleID, bundlePath: info?.bundlePath ?? bundle,
                    mainPID: info?.pid, pids: [], memoryBytes: 0, cpuPercent: 0,
                    hostedCommands: [], hostedCPUPercent: 0))
            }
            groupOfProcess[i] = g
            groups[g].pids.append(proc.pid)
            groups[g].memoryBytes += proc.footprintBytes
            groups[g].cpuPercent += proc.cpuPercent
        }

        // Attach terminal work to the app that hosts it: Terminal → login → zsh → claude.
        for proc in processes where proc.hasTTY && !shells.contains(proc.name) {
            var cursor = proc.ppid
            for _ in 0..<32 {
                guard cursor > 1, let parent = tree.index(cursor) else { break }
                let g = groupOfProcess[parent]
                if groups[g].kind == .app || groups[g].kind == .menuBar {
                    if !groups[g].hostedCommands.contains(proc.name) { groups[g].hostedCommands.append(proc.name) }
                    groups[g].hostedCPUPercent += proc.cpuPercent
                    break
                }
                cursor = processes[parent].ppid
            }
        }

        return groups.sorted { $0.memoryBytes > $1.memoryBytes }
    }
}
