import AppKit
import RamCleanCore
import SwiftUI

@main
struct RamCleanApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @StateObject private var updater = Updater.shared
    @StateObject private var alwaysOpen = AlwaysOpen.shared

    init() { OnlyCopy.claimOrExit() }

    var body: some Scene {
        Window("RamClean", id: "main") {
            MainView()
                .environmentObject(model)
                .frame(minWidth: 820, minHeight: 540)
        }
        .defaultSize(width: 960, height: 640)

        MenuBarExtra {
            MenuBarView().environmentObject(model)
        } label: {
            MenuBarLabel(status: model.menuBar)
        }
        .menuBarExtraStyle(.window)

        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }.disabled(!updater.canCheck)
                if !model.licensing.config.isFree { Button("Licence…") { model.showLicenceSettings() } }
            }
            CommandGroup(replacing: .appTermination) {
                // With Always open on, ⌘Q only puts the windows away, so a stray one doesn't stop it watching.
                if alwaysOpen.isOn {
                    Button("Close Windows and Keep Watching") { NSApp.windows.filter { $0.styleMask.contains(.titled) }.forEach { $0.close() } }
                        .keyboardShortcut("q")
                    Button("Quit RamClean") { alwaysOpen.quitOnPurpose() }.keyboardShortcut("q", modifiers: [.command, .option])
                } else {
                    Button("Quit RamClean") { alwaysOpen.quitOnPurpose() }.keyboardShortcut("q")
                }
            }
        }

        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            AppModel.shared.start()
            AlwaysOpen.shared.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AlwaysOpen.shared.noteTerminating()
            AppModel.shared.resumeAllBuilds()
            AppModel.shared.saveHabits()
            AppModel.shared.endAllEase()
        }
    }

    // Keep watching from the menu bar after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Only one RamClean runs at a time: a second copy (from another folder, say) would write over
/// the first one's habits. The second shows the first and leaves.
enum OnlyCopy {
    private static var lock: InstanceLock?

    static func claimOrExit() {
        let directory = QuitMarker.standard.url.deletingLastPathComponent()
        // A copy that's being replaced may take a moment to finish saving and go.
        for _ in 0..<20 {
            lock = InstanceLock(directory: directory)
            if lock != nil { return }
            usleep(100_000)
        }
        let mine = ProcessInfo.processInfo.processIdentifier
        NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first { $0.processIdentifier != mine }?.activate()
        exit(0)
    }
}

struct MenuBarLabel: View {
    @ObservedObject var status: MenuBarStatus
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: status.tight ? "memorychip.fill" : "memorychip")
            // Normally the number is written on the item's button (see MenuBarStatus); this is the fallback.
            if !status.writesNumber { Text(status.text).monospacedDigit() }
        }
        // The menu bar item is always alive, so it lends the model a way to open the window.
        .onAppear {
            // The item's button exists once the label is on screen.
            DispatchQueue.main.async { status.adopt() }
            let model = AppModel.shared
            model.openMainWindow = { openWindow(id: "main") }
            model.openSettings = { openSettings() }
            // Until setup is done, open the window (which shows it) even if it was closed last time.
            if !SetupView.isDone { openWindow(id: "main") }
        }
    }
}
