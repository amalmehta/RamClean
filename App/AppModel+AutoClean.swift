import AppKit
import RamCleanCore

/// Cleaning up by itself, and undoing it.
extension AppModel {
    /// Every check: if a clean is due (apps every 15 minutes; build folders every `autoCleanHours`,
    /// or sooner when the disk is on course to fill), quit idle deadweight apps and trash old
    /// projects' build folders, then send one notification with Undo when it did something. Off unless you turned it on; held while
    /// notifications are paused, since that's when you're presenting or on a call.
    func checkAutoClean(_ s: SystemSnapshot, _ list: [Assessment], now: Date) {
        let policy = AutoCleanPolicy(prefs: prefs)
        guard !autoCleaning, licensing.state().unlocksActions,
              let plan = policy.due(clock: autoCleanClock, system: s, diskFullInDays: diskFullInDays, now: now) else { return }
        autoCleaning = true
        autoCleanClock.ran(plan, at: now)
        if let data = try? JSONEncoder().encode(autoCleanClock) { UserDefaults.standard.set(data, forKey: Self.autoCleanClockKey) }
        let candidates = plan.quitApps ? policy.appsToQuit(list) : []
        Task {
            var quit: [QuitApp] = []
            for a in candidates {
                if await autoQuit(a, now: now) { quit.append(QuitApp(key: a.group.habitKey, name: a.group.name, bytes: a.group.memoryBytes)) }
            }
            let finish = { (trashed: [TrashedItem]) in
                self.autoCleaning = false
                guard let done = AutoCleanUndo.after(self.lastAutoClean, quit: quit, trashed: trashed, trigger: plan.trigger, at: now) else { return }
                self.lastAutoClean = done.undo
                self.notifier.autoCleaned(done.notice)
            }
            guard plan.clearBuildFolders else { return finish([]) }
            // Work from a fresh scan (a refresh takes about a second), never an old list.
            scanWaiters.append { report in
                let folders = policy.foldersToTrash(report, now: Date())
                guard !folders.isEmpty else { return finish([]) }
                self.trash(folders, automatic: true) { moved, _ in finish(moved) }
            }
            scanDisk(byUser: false)
        }
    }

    /// A heavy app just opened (a work tool, or one last seen over a gigabyte) while memory is
    /// filling: quit the idle deadweight apps now rather than at the next sweep, small ones too,
    /// so the room is there before the new app needs it. Same rules as the sweep otherwise (same
    /// idle wait, every protection, unsaved-changes check), one notice with Undo.
    func makeRoom(for key: String, name: String, bundleID: String?, now: Date) {
        let policy = AutoCleanPolicy(prefs: prefs)
        let heavy = policy.isHeavy(bundleID: bundleID, lastSeenMB: heavyPeakMB[key])
        guard !autoCleaning, !notificationsPaused, let s = system, licensing.state().unlocksActions,
              let plan = policy.makeRoom(heavy: heavy, clock: autoCleanClock, system: s, now: now) else { return }
        let candidates = policy.appsToQuit(assessments, minMB: AutoCleanPolicy.makeRoomMinMB, excluding: key)
        guard !candidates.isEmpty else { return }
        autoCleaning = true
        autoCleanClock.ran(plan, at: now)
        if let data = try? JSONEncoder().encode(autoCleanClock) { UserDefaults.standard.set(data, forKey: Self.autoCleanClockKey) }
        Task {
            var quit: [QuitApp] = []
            for a in candidates {
                if await autoQuit(a, now: now) { quit.append(QuitApp(key: a.group.habitKey, name: a.group.name, bytes: a.group.memoryBytes)) }
            }
            autoCleaning = false
            guard let done = AutoCleanUndo.after(lastAutoClean, quit: quit, trashed: [], trigger: .makeRoom, madeRoomFor: name, at: now) else { return }
            lastAutoClean = done.undo
            notifier.autoCleaned(done.notice)
        }
    }

    /// Remembers Dock apps seen at a gigabyte or more, for `makeRoom`.
    func noteHeavyApps(_ list: [Assessment]) {
        var changed = false
        for a in list where a.group.kind == .app && a.group.memoryMB >= AutoCleanPolicy.heavyMB
            && a.group.memoryMB > (heavyPeakMB[a.group.habitKey] ?? 0) * 1.1 {
            heavyPeakMB[a.group.habitKey] = a.group.memoryMB
            changed = true
        }
        if changed { UserDefaults.standard.set(heavyPeakMB, forKey: Self.heavyPeakKey) }
    }

    /// Quits one app with nobody asked, if it's still safe to: not in front, and no unsaved
    /// changes (checked through Accessibility; without it, the app's own save prompt is the
    /// backstop). Nothing is learned from the quit itself, since it wasn't your answer.
    private func autoQuit(_ a: Assessment, now: Date) async -> Bool {
        let key = a.group.habitKey
        let apps = Self.runningApps(key)
        guard !apps.isEmpty, !quitting.contains(key), !apps.contains(where: \.isActive) else { return false }
        if await Self.anyUnsavedDocuments(apps.map(\.processIdentifier)) { return false }
        if await isBusyNow(a.group.pids) { return false }
        // You may have switched to it while the unsaved check ran.
        let still = Self.runningApps(key)
        guard !still.isEmpty, !still.contains(where: \.isActive), frontmost?.key != key else { return false }
        still.forEach { $0.terminate() }
        kills.recordKill(KillRecord(key: key, name: a.group.name, killedAt: now, source: Self.autoCleanSource,
                                    memoryBytes: a.group.memoryBytes))
        autoQuitFeatures[key] = a.features
        habitStore.log(.autoQuit, key: key, name: a.group.name,
                       detail: "Idle \(Format.duration(minutes: a.features.minutesSinceActive)), deadweight score \(Int(a.score * 100))%",
                       bytes: a.group.memoryBytes, at: now)
        refreshEvents()
        return true
    }

    /// Undo for the last automatic clean: puts the trashed folders back and reopens the apps.
    /// Reopening counts as "keep", so the model learns from the mistake. Returns a message naming
    /// what couldn't go back, or nil. The Activity Log's Undo calls this directly, so it works even
    /// when macOS doesn't pass a notification button press on to RamClean.
    @discardableResult
    func undoAutoClean() -> String? {
        guard let last = lastAutoClean else {
            return "That clean was already undone or dismissed, or is over a week old. Folders it moved may still be in the Trash (Put Back in Finder), and apps open as usual."
        }
        lastAutoClean = nil
        if let lt = lastTrashed, Set(lt.items.map(\.item.path)) == Set(last.trashed.map(\.item.path)) { lastTrashed = nil }
        let failures = putBack(last.trashed)
        last.apps.forEach(relaunch)
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    /// Hides the Activity Log's Undo for the last automatic clean, leaving everything as it is.
    func dismissAutoCleanUndo() { lastAutoClean = nil }

    static func loadAutoCleanClock() -> AutoCleanClock {
        guard let data = UserDefaults.standard.data(forKey: autoCleanClockKey),
              let clock = try? JSONDecoder().decode(AutoCleanClock.self, from: data) else { return AutoCleanClock() }
        return clock
    }
}
