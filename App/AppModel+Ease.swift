import Foundation
import RamCleanCore

/// Easing: slowing apps that burn CPU in the background, and giving the speed back.
extension AppModel {
    static let easedKey = "RamCleanEased"

    /// Every check: ease what newly qualifies, restore what you've gone back to or what got busy.
    /// Silent on purpose. Nothing is quit, so there's nothing to ask or undo; the Activity Log
    /// and the "Eased" tag say what happened. With easing off this only restores.
    func checkEase(_ list: [Assessment], now: Date) {
        var effective = prefs
        if !licensing.state().unlocksActions { effective.easeEnabled = false }
        guard effective.easeEnabled || !easeLedger.keys.isEmpty else { return }
        var ledger = easeLedger
        let change = ledger.update(list, prefs: effective, loadPerCore: Ease.loadPerCore() ?? 0, saving: Ease.saving(), now: now)
        guard !change.isEmpty || ledger.backedOff != easeLedger.backedOff else { return }
        change.restore.forEach { Ease.restore($0) }
        change.slow.forEach { Ease.slow($0) }
        easeLedger = ledger
        for (key, entry) in change.started {
            habitStore.log(.eased, key: key, name: entry.name, detail: EaseLedger.detail(cpu: entry.cpu), at: now)
        }
        if !change.started.isEmpty { refreshEvents() }
    }

    /// You switched to it: full speed now, not at the next check.
    func endEase(_ key: String) {
        guard easeLedger.keys.contains(key) else { return }
        var ledger = easeLedger
        ledger.remove(key).forEach { Ease.restore($0) }
        easeLedger = ledger
    }

    /// RamClean is quitting: nothing stays slowed with nobody left to restore it.
    func endAllEase() {
        guard !easeLedger.keys.isEmpty else { return }
        var ledger = easeLedger
        ledger.removeAll().forEach { Ease.restore($0) }
        easeLedger = ledger
    }

    /// At launch: if RamClean crashed last time, the apps it had eased are still slowed.
    /// Restore them; any that still qualify are eased again at the first check.
    func restoreLeftoverEase() {
        defer { UserDefaults.standard.removeObject(forKey: Self.easedKey) }
        guard let data = UserDefaults.standard.data(forKey: Self.easedKey),
              let left = try? JSONDecoder().decode(EaseLedger.self, from: data) else { return }
        left.allPIDs.forEach { Ease.restore($0) }
    }

    static func saveEased(_ ledger: EaseLedger) {
        if ledger.keys.isEmpty { UserDefaults.standard.removeObject(forKey: easedKey) }
        else if let data = try? JSONEncoder().encode(ledger) { UserDefaults.standard.set(data, forKey: easedKey) }
    }
}
