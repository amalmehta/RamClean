import Darwin
import Foundation
import os

// RamClean Keeper: opens RamClean at login and opens it again whenever it closes without you
// choosing Quit in RamClean. launchd runs it (com.amalmehta.RamClean.Keeper.plist) and restarts
// it if it fails; it exits with 0, and stays gone, once you quit RamClean on purpose. RamClean
// starts it again each time it opens. It sleeps in the kernel until RamClean exits, waking every five
// minutes to see that RamClean isn't frozen.

let log = Logger(subsystem: "com.amalmehta.RamClean", category: "keeper")
let marker = QuitMarker.standard
let data = marker.url.deletingLastPathComponent()

/// …/RamClean.app/Contents/MacOS/RamClean Keeper → …/RamClean.app
let app = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Opens RamClean hidden (just its menu bar item), the way Finder would, and waits for it to appear.
func openRamClean() -> pid_t? {
    guard FileManager.default.fileExists(atPath: app.path) else {
        log.notice("RamClean is no longer at its old place; stopping")
        exit(0)
    }
    do {
        if try !Opening.run("/usr/bin/open", ["-g", "-j", app.path], limit: Opening.openLimit) {
            log.error("open didn't finish in \(Int(Opening.openLimit)) s; waiting for RamClean anyway")
        }
    } catch {
        log.error("Couldn't run open: \(error.localizedDescription, privacy: .public)")
        return nil
    }
    let pid = Opening.wait(Opening.appearLimit) { RunningCopy.pid() }
    if pid == nil { log.error("RamClean didn't appear in \(Int(Opening.appearLimit)) s") }
    return pid
}

func loadPerCore() -> Double {
    var load = 0.0
    return getloadavg(&load, 1) == 1 ? load / Double(max(1, ProcessInfo.processInfo.activeProcessorCount)) : 0
}

/// Waits until RamClean exits, closing it if it has frozen. Returns what ended it, in words.
func watch(_ pid: pid_t) -> String {
    let exit = ExitWatch(pid: pid)
    var freeze = FreezePolicy()
    while true {
        if case .exited(let status) = exit.wait(freeze.nextLook) { return CloseReport.describe(status: status) }
        guard let quiet = freeze.frozenFor(Heartbeat.load(from: data), pid: pid, held: FreezePolicy.isHeld(pid),
                                           loadPerCore: loadPerCore(), uptime: ProcessInfo.processInfo.systemUptime) else { continue }
        log.error("RamClean has been frozen for \(Int(quiet)) s; closing it")
        kill(pid, SIGTERM)
        if exit.wait(10) == .stillRunning {
            kill(pid, SIGKILL)
            _ = exit.wait(30)
        }
        return "It had stopped responding for \(Int(quiet / 60)) minutes"
    }
}

var policy = RelaunchPolicy()
var current = RunningCopy.pid()
if current == nil {
    // Login: whatever was decided last session is over.
    marker.clear()
    current = openRamClean()
}
while true {
    let since = Date()
    var ended: String?
    if let pid = current {
        log.info("Watching RamClean (pid \(pid))")
        ended = watch(pid)
    }
    // A second copy that found the first one running exits at once; the first is still there.
    if let other = RunningCopy.pid() { current = other; continue }
    let intent = marker.read()
    switch policy.next(intent: intent, ranFor: Date().timeIntervalSince(since)) {
    case .stop:
        log.notice("RamClean was quit on purpose; stopping")
        exit(0)
    case .relaunch(let delay):
        // RamClean knows better than its exit status does when something asked it to quit.
        if intent == nil, let ended {
            let reason = QuitNote(directory: data).take() ?? ended
            log.notice("RamClean closed: \(reason, privacy: .public)")
            CloseReport(date: Date(), reason: reason).save(in: data)
        }
        log.notice("Opening RamClean again in \(Int(delay)) s")
        Thread.sleep(forTimeInterval: delay)
        if let other = RunningCopy.pid() { current = other; continue }
        // Quit chosen in a copy you opened during the wait.
        if marker.read() == .user { exit(0) }
        marker.clear()
        current = openRamClean()
    }
}
