import ApplicationServices
import Foundation
import RamCleanCore

/// Telling you when an app has stopped responding, with Force Quit one tap away.
extension AppModel {
    /// Every check: ask each Dock app whether it still answers, and tell you about one that
    /// hasn't for `StuckWatch.stuckSeconds`. Needs Accessibility access; without it nothing is
    /// asked. Apps RamClean is already quitting have their own Force Quit offer, and the app in
    /// front is skipped: you can see that one.
    func checkStuck(_ list: [Assessment], now: Date) {
        guard prefs.noticeStuckApps, AXIsProcessTrusted(), !stuckChecking else {
            if !prefs.noticeStuckApps, !stuckWatch.open.isEmpty { endStuck() }
            return
        }
        // On a call the asking waits too. What's already known is kept, so an app that stopped
        // answering before the call is told about as soon as the call ends.
        if holdingForCall { return }
        let apps = list.filter { a in
            let key = a.group.habitKey
            return a.group.kind == .app && a.group.mainPID != nil && frontmost?.key != key && !quitting.contains(key) && !pendingRelaunch.contains(key)
                && (!awaitingForceQuit.contains(key) || stuckWatch.open.contains(key))
        }
        let load = Ease.loadPerCore() ?? 0
        stuckChecking = true
        Task {
            defer { stuckChecking = false }
            var unresponsive: Set<String> = []
            // Not asked at all while overloaded: every answer would be late, and asking costs time.
            if load < EaseLedger.backOffLoad {
                for a in apps {
                    if let pid = a.group.mainPID, await Self.isUnresponsive([pid]) { unresponsive.insert(a.group.habitKey) }
                }
            }
            let change = stuckWatch.update(unresponsive: unresponsive, running: Set(apps.map(\.group.habitKey)),
                                           loadPerCore: load, now: now)
            for key in change.recovered {
                awaitingForceQuit.remove(key)
                notifier.withdraw([Notifier.stuckID(key)])
            }
            for key in change.stuck {
                guard let a = apps.first(where: { $0.group.habitKey == key }) else { continue }
                awaitingForceQuit.insert(key)
                if !notificationsPaused { notifier.stuck(key: key, StuckWatch.notice(a.group.name)) }
            }
        }
    }

    /// The setting was turned off: take back every notice.
    private func endStuck() {
        for key in stuckWatch.open {
            awaitingForceQuit.remove(key)
            notifier.withdraw([Notifier.stuckID(key)])
        }
        stuckWatch = StuckWatch()
    }
}
