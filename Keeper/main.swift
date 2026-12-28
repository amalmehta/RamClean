import Darwin
import Foundation
import os

// RamClean Keeper: opens RamClean at login and opens it again whenever it closes without you
// choosing Quit in RamClean. launchd runs it (com.amalmehta.RamClean.Keeper.plist) and restarts
// it if it fails; it exits with 0, and stays gone, once you quit RamClean on purpose. RamClean
// starts it again each time it opens. It sleeps in the kernel until RamClean exits: no polling.

let log = Logger(subsystem: "com.amalmehta.RamClean", category: "keeper")
let marker = QuitMarker.standard

/// …/RamClean.app/Contents/MacOS/RamClean Keeper → …/RamClean.app
let app = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Opens RamClean hidden (just its menu bar item), the way Finder would, and waits for it to appear.
func openRamClean() -> pid_t? {
    guard FileManager.default.fileExists(atPath: app.path) else {
        log.notice("RamClean is no longer at its old place; stopping")
        exit(0)
    }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    task.arguments = ["-g", "-j", app.path]
    do { try task.run() } catch {
        log.error("Couldn't run open: \(error.localizedDescription, privacy: .public)")
        return nil
    }
    task.waitUntilExit()
    for _ in 0..<40 {
        if let pid = RunningCopy.pid() { return pid }
        usleep(500_000)
    }
    return nil
}

func waitForExit(of pid: pid_t) {
    let done = DispatchSemaphore(value: 0)
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
    source.setEventHandler { done.signal() }
    source.activate()
    // It may have gone before the source was watching.
    if kill(pid, 0) != 0, errno == ESRCH { done.signal() }
    done.wait()
    source.cancel()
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
    if let pid = current {
        log.info("Watching RamClean (pid \(pid))")
        waitForExit(of: pid)
    }
    // A second copy that found the first one running exits at once; the first is still there.
    if let other = RunningCopy.pid() { current = other; continue }
    switch policy.next(intent: marker.read(), ranFor: Date().timeIntervalSince(since)) {
    case .stop:
        log.notice("RamClean was quit on purpose; stopping")
        exit(0)
    case .relaunch(let delay):
        log.notice("RamClean closed; opening it again in \(Int(delay)) s")
        Thread.sleep(forTimeInterval: delay)
        if let other = RunningCopy.pid() { current = other; continue }
        // Quit chosen in a copy you opened during the wait.
        if marker.read() == .user { exit(0) }
        marker.clear()
        current = openRamClean()
    }
}
