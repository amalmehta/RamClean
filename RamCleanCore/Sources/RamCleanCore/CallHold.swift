import Foundation

/// Questions wait while you're on a call or recording: a "Quit Slack?" banner over a shared screen,
/// or when you can't look at it, is friction. "On a call" is read as a Dock app (or one of its
/// helpers, such as a browser's) taking sound in from a microphone. Background listeners that
/// aren't Dock apps (Siri, dictation helpers) don't count, or questions would never come.
///
/// Nothing is lost by waiting: every question held here is asked again by the next check that
/// finds it still true.
public struct CallHold: Equatable, Sendable {
    /// The longest one stretch of microphone use holds questions. An app that never lets go of the
    /// microphone would otherwise silence RamClean for good. A guess, not measured.
    public static let longest: TimeInterval = 2 * 3600

    private var since: Date?

    public init() {}

    /// The Dock app using the microphone, if any: the first by name, so the answer is steady.
    public static func app(recording: Set<Int32>, groups: [AppGroup]) -> String? {
        guard !recording.isEmpty else { return nil }
        return groups.filter { $0.kind == .app && !recording.isDisjoint(with: $0.pids) }.map(\.name).min()
    }

    /// The menu bar panel's line while questions wait, so the silence has a visible reason.
    public static func note(_ app: String) -> String { "Holding questions while \(app) uses the microphone" }

    /// Whether questions wait now. True from when the microphone comes into use until it's let go,
    /// or until `longest` has passed; after that, not again until it has been let go.
    public mutating func update(micInUse: Bool, now: Date) -> Bool {
        guard micInUse else { since = nil; return false }
        let start = since ?? now
        since = start
        return now.timeIntervalSince(start) < Self.longest
    }
}
