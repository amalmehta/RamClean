import AppKit
import RamCleanCore

/// The trial and licence, and the check every action goes through.
extension AppModel {
    /// Watching and recommendations are free; acting needs the trial or a licence. When it's
    /// locked, says so and offers to buy or enter a key (once, even for "Quit all").
    func allowed(_ action: String) -> Bool {
        licence = licensing.state()
        if licence.unlocksActions { return true }
        guard Date().timeIntervalSince(lastLicenceAlert) > 2 else { return false }
        let config = licensing.config
        let alert = NSAlert()
        alert.messageText = "\(action) needs a licence"
        alert.informativeText = licence.detail(config)
        alert.addButton(withTitle: "Buy \(config.name) – \(config.price)")
        alert.addButton(withTitle: "Enter Licence Key…")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn: buy()
        case .alertSecondButtonReturn: showLicenceSettings()
        default: break
        }
        lastLicenceAlert = Date()
        return false
    }

    func buy() { NSWorkspace.shared.open(licensing.config.checkoutURL) }

    func showLicenceSettings() {
        settingsTab = .licence
        openSettings?()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Called after every check: refreshes the state, and re-checks the key with Lemon Squeezy
    /// when it's due (daily, or hourly while offline).
    func updateLicence() {
        let state = licensing.state()
        if state != licence { licence = state }
        guard licensing.needsCheck(), !checkingLicence else { return }
        Task { await checkLicence() }
    }

    func checkLicence() async {
        checkingLicence = true
        let problem = await licensing.refresh()
        checkingLicence = false
        if case .rejected(let why) = problem { licenceProblem = "Your licence was removed from this Mac: \(why)" }
        licence = licensing.state()
        licenceRecord = licensing.record
    }

    /// Returns an error message, or nil once the key is active on this Mac.
    func activateLicence(_ key: String) async -> String? {
        defer { licence = licensing.state(); licenceRecord = licensing.record }
        do {
            try await licensing.activate(key: key)
            licenceProblem = nil
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func deactivateLicence() async -> String? {
        defer { licence = licensing.state(); licenceRecord = licensing.record }
        do {
            try await licensing.deactivate()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Removes the key from this Mac without telling the server (for when it can't be reached).
    func forgetLicence() {
        licensing.forget()
        licence = licensing.state()
        licenceRecord = nil
    }
}
