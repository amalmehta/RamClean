import Foundation

/// The list of running apps, kept between checks so the app doesn't have to ask macOS about every
/// app each time. The caller adds and removes apps as macOS announces them; the whole list is read
/// again after `refreshEvery`, after `invalidate()`, and while any app in it is still starting.
public struct RunningAppCache: Sendable {
    /// How stale an app's Dock-icon flag can get: it's the one detail that changes while an app runs.
    public static let refreshEvery: TimeInterval = 60

    public private(set) var apps: [RunningAppInfo] = []
    private var refreshedAt: Date?
    private var stale = true

    public init() {}

    public func needsRefresh(now: Date) -> Bool {
        guard !stale, let refreshedAt else { return true }
        let age = now.timeIntervalSince(refreshedAt)
        return age >= Self.refreshEvery || age < 0
    }

    public mutating func replace(_ all: [RunningAppInfo], now: Date) {
        apps = all
        refreshedAt = now
        stale = all.contains { !Self.isComplete($0) }
    }

    public mutating func add(_ app: RunningAppInfo) {
        // An app that's still starting may not have its name or bundle yet: read the list again.
        guard Self.isComplete(app) else { stale = true; return }
        if let i = apps.firstIndex(where: { $0.pid == app.pid }) { apps[i] = app } else { apps.append(app) }
    }

    public mutating func remove(pid: Int32) {
        guard pid > 0, let i = apps.firstIndex(where: { $0.pid == pid }) else { stale = true; return }
        apps.remove(at: i)
    }

    public mutating func invalidate() { stale = true }

    static func isComplete(_ app: RunningAppInfo) -> Bool {
        app.pid > 0 && !app.name.isEmpty && app.bundlePath != nil
    }
}
