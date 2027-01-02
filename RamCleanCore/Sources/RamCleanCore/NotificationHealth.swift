import Foundation

/// Why notifications aren't reaching you.
public enum NotificationTrouble: Equatable, Sendable {
    /// Turned off for RamClean in System Settings.
    case off
    /// Allowed, but macOS refused the last one.
    case failing

    public var text: String {
        switch self {
        case .off: return "Notifications are off, so alerts only show here"
        case .failing: return "macOS didn't show RamClean's last notification"
        }
    }
}

/// Follows what macOS says about notifications: whether they're allowed, and how each one went.
public struct NotificationHealth: Equatable, Sendable {
    private var isOff = false
    private var lastFailed = false

    public init() {}

    public var trouble: NotificationTrouble? { isOff ? .off : lastFailed ? .failing : nil }

    public mutating func allowed(_ yes: Bool) {
        isOff = !yes
        if isOff { lastFailed = false } // said already, and it's why
    }

    public mutating func sent(failed: Bool, notAllowed: Bool = false) {
        if notAllowed { allowed(false); return }
        lastFailed = failed
        if !failed { isOff = false }
    }
}
