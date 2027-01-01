import AppKit
import RamCleanCore

/// Restarting swollen apps while nobody is at the Mac.
extension AppModel {
    static let awayRestartsKey = "RamCleanAwayRestarts"

    /// macOS reopens an app's windows when it starts again: "Close windows when quitting an
    /// application" (System Settings → Desktop & Dock) is turned off.
    static var macKeepsWindows: Bool { UserDefaults.standard.bool(forKey: "NSQuitAlwaysKeepsWindows") }

    /// Every check while you're away: restart the apps `AwayRestartPolicy` picks, one by one.
    /// Each is checked again just before (still not in front, no unsaved changes, not busy).
    func checkAwayRestart(_ list: [Assessment], now: Date) {
        guard prefs.restartSwollenWhileAway, !awayRestarting, licensing.state().unlocksActions else { return }
        let picks = AwayRestartPolicy(prefs: prefs).apps(
            list, grown: grown, awayFor: awaySince.map { now.timeIntervalSince($0) },
            keepsWindows: Self.macKeepsWindows, canSeeUnsaved: AXIsProcessTrusted(), last: awayRestarts, now: now)
        guard !picks.isEmpty else { return }
        awayRestarting = true
        Task {
            for a in picks {
                guard let freed = grown[a.group.habitKey]?.freed, await awayRestart(a, freed: freed, now: now) else { continue }
                awayRestartsDone.append((a.group.name, freed))
            }
            awayRestarting = false
            // You may have come back while it was waiting for an app to exit.
            if awaySince == nil { announceAwayRestarts() }
        }
    }

    /// True once the app has exited (it's reopened as it does). An app that doesn't exit within
    /// `exitWait` is showing a prompt or stuck: it's left as it is.
    private func awayRestart(_ a: Assessment, freed: UInt64, now: Date) async -> Bool {
        let key = a.group.habitKey
        let apps = Self.runningApps(key)
        guard !apps.isEmpty, !quitting.contains(key), !pendingRelaunch.contains(key),
              !apps.contains(where: \.isActive) else { return false }
        let pids = apps.map(\.processIdentifier)
        if await Self.anyUnsavedDocuments(pids) { return false }
        if await isBusyNow(a.group.pids) { return false }
        // You may have come back, or switched to it, while those checks ran.
        let still = Self.runningApps(key)
        guard awaySince != nil, !still.isEmpty, !still.contains(where: \.isActive) else { return false }
        awayRestarts[key] = now
        UserDefaults.standard.set(awayRestarts, forKey: Self.awayRestartsKey)
        pendingRelaunch.insert(key)
        still.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(AwayRestartPolicy.exitWait)
        while Date() < deadline {
            try? await Task.sleep(for: .seconds(1))
            if !Self.runningApps(key).contains(where: { pids.contains($0.processIdentifier) }) {
                habitStore.log(.restarted, key: key, name: a.group.name,
                               detail: "\(QuietWork.awayPrefix), to free about \(Format.bytes(freed)) it had built up", at: Date())
                refreshEvents()
                return true
            }
        }
        // Still open: don't reopen it when it's quit later.
        pendingRelaunch.remove(key)
        return false
    }

    /// When you're back: one notice for everything restarted meanwhile.
    func announceAwayRestarts() {
        guard !awayRestarting, let text = AwayRestartPolicy.notice(awayRestartsDone) else { return }
        awayRestartsDone = []
        notifier.restartedWhileAway(text)
    }
}
