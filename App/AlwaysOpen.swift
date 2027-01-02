import AppKit
import RamCleanCore
import ServiceManagement
import os

/// Keeps RamClean open: a small background helper (RamClean Keeper) opens it at login and again
/// whenever it closes without you choosing Quit in RamClean.
@MainActor
final class AlwaysOpen: ObservableObject {
    static let shared = AlwaysOpen()
    private nonisolated static let label = "com.amalmehta.RamClean.Keeper"
    private static let registeredKey = "RamCleanKeeperRegisteredFor"
    private nonisolated static let log = Logger(subsystem: "com.amalmehta.RamClean", category: "always-open")

    @Published private(set) var status: SMAppService.Status
    @Published private(set) var problem: String?
    private let service = SMAppService.agent(plistName: "\(label).plist")

    /// Set by Quit in RamClean's own menus, the one way to close it that lasts.
    private var quittingOnPurpose = false
    private var asking = false

    private init() { status = service.status }

    var isOn: Bool { status == .enabled || status == .requiresApproval }

    /// Asks macOS again, off the main thread: the answer comes from another process and can be
    /// slow. One question at a time.
    func refresh() {
        guard !asking else { return }
        asking = true
        Task.detached(priority: .utility) {
            let now = SMAppService.agent(plistName: "\(Self.label).plist").status
            await MainActor.run {
                self.asking = false
                if now != self.status { self.status = now }
            }
        }
    }

    /// For right after turning it on or off, where the next line needs the answer.
    private func refreshNow() {
        let now = service.status
        if now != status { status = now }
    }

    /// Called once at launch: makes sure the Keeper is watching this copy.
    func start() {
        QuitMarker.standard.clear()
        QuitNote(directory: QuitMarker.standard.url.deletingLastPathComponent()).clear()
        let hadLoginItem = SMAppService.mainApp.status == .enabled
        // `--keep-open` comes from scripts/build.sh --install.
        if CommandLine.arguments.contains("--keep-open") || (hadLoginItem && !isOn && Self.isInstalled) {
            Task { await set(true) }
        } else if isOn, UserDefaults.standard.string(forKey: Self.registeredKey) != Self.thisCopy, Self.isInstalled {
            // macOS ties the helper to the exact build that registered it, so an updated or moved
            // RamClean has to register again.
            Task { await register() }
        } else if status == .enabled {
            kickstart()
        }
    }

    func set(_ on: Bool) async {
        problem = nil
        if on {
            guard Self.isInstalled else {
                problem = "Move RamClean to your Applications folder and open it from there first, so macOS can always find it."
                return
            }
            await register()
            // The Keeper opens RamClean at login too, so the older login item would only double it.
            if isOn, SMAppService.mainApp.status != .notRegistered { try? await SMAppService.mainApp.unregister() }
        } else {
            do {
                try await service.unregister()
                UserDefaults.standard.removeObject(forKey: Self.registeredKey)
            } catch {
                problem = "Couldn't turn off Always open: \(error.localizedDescription)"
            }
        }
        refreshNow()
    }

    private func register() async {
        if service.status == .enabled { try? await service.unregister() }
        // macOS can refuse for a moment while it finishes removing the old registration.
        for attempt in 1...5 {
            do {
                try service.register()
                break
            } catch {
                if service.status == .requiresApproval { break } // registered; waiting for you in Login Items
                Self.log.error("Registering the Keeper failed (try \(attempt)): \(error.localizedDescription, privacy: .public)")
                if attempt == 5 { problem = "Couldn't turn on Always open: \(error.localizedDescription)" }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        refreshNow()
        if isOn {
            UserDefaults.standard.set(Self.thisCopy, forKey: Self.registeredKey)
            if status == .enabled { kickstart() }
        }
    }

    /// Starts the Keeper if it isn't running (it stops after you quit RamClean on purpose).
    private func kickstart() {
        DispatchQueue.global(qos: .utility).async {
            let result = try? ToolRunner.run(["/bin/launchctl", "kickstart", "gui/\(getuid())/\(Self.label)"], timeout: 10)
            if result?.status != 0 { Self.log.error("Couldn't start the Keeper: \(result?.output ?? "launchctl didn't run", privacy: .public)") }
        }
    }

    // MARK: - Quitting

    func quitOnPurpose() {
        quittingOnPurpose = true
        NSApp.terminate(nil)
        quittingOnPurpose = false // still here: something cancelled the quit
    }

    /// The updater closes RamClean and opens the new version itself.
    func updaterIsRelaunching() { quittingOnPurpose = true }

    /// Tells the Keeper why RamClean is closing. Nothing is written for a quit from anywhere
    /// else (the Dock, another app), so the Keeper opens RamClean again.
    func noteTerminating() {
        if quittingOnPurpose {
            QuitMarker.standard.write(.user)
        } else if Self.sessionIsEnding {
            QuitMarker.standard.write(.sessionEnding)
        } else {
            QuitNote(directory: QuitMarker.standard.url.deletingLastPathComponent()).write(Self.whoAsked)
        }
    }

    /// Who sent the quit request being answered, for the Activity Log.
    private static var whoAsked: String {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == AEEventID(kAEQuitApplication) else {
            return "It quit without being asked to from outside"
        }
        let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? 0
        var name = [CChar](repeating: 0, count: 256)
        if let app = NSRunningApplication(processIdentifier: pid)?.localizedName { return "\(app) asked it to quit" }
        if pid > 0, proc_name(pid, &name, UInt32(name.count)) > 0 { return "\(String(cString: name)) asked it to quit" }
        return "Another app asked it to quit"
    }

    /// macOS gives a reason in the quit request it sends at logout, restart and shutdown, and only then.
    private static var sessionIsEnding: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else { return false }
        return reason.typeCodeValue != 0
    }

    // MARK: - This copy

    /// In an Applications folder, not a build folder, a disk image or Downloads: somewhere that
    /// will still be there at the next login.
    static var isInstalled: Bool {
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        return ["/Applications/", NSHomeDirectory() + "/Applications/"].contains { path.hasPrefix($0) }
    }

    /// Changes with every build and place.
    private static var thisCopy: String {
        let built = Bundle.main.executableURL
            .flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        return "\(Bundle.main.bundlePath)|\(built?.timeIntervalSince1970 ?? 0)"
    }
}
