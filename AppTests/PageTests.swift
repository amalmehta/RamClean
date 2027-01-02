@testable import RamCleanCore
import SwiftUI
import Vision
import XCTest

/// Opens every page with sample data and reads what's on it, the way you would: from the picture.
/// A page that's blank, or missing what it's for, fails.
@MainActor
final class PageTests: XCTestCase {
    private var dir: URL!
    private var model: AppModel!
    private var lastPicture: NSBitmapImageRep?
    private let now = Date()
    private let gb: Int64 = 1_000_000_000

    override func setUp() async throws {
        _ = NSApplication.shared // what the views and the model ask about windows
        UserDefaults.standard.register(defaults: [SetupView.doneKey: true])
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writeSampleData()
        model = AppModel(directory: dir)
        model.show(SystemSnapshot(totalMemory: 32 << 30, usedMemory: 27 << 30, swapUsed: 2 << 30, pressure: .warning, cpuPercent: 34,
                                  diskTotal: 1000 * gb, diskFree: 40 * gb),
                   [assessment("Spotify", .deadweight, gb: 2), assessment("Slack", .deadweight, gb: 1), assessment("Xcode", .keep, gb: 6),
                    assessment("Safari", .protected(.alwaysKeep), gb: 3)],
                   diskFullInDays: 5)
    }

    override func tearDown() async throws {
        model = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Pages

    func testOverview() throws { try main(.overview, shows: ["Memory", "Disk used", "Full in ~5 days", "Spotify", "Xcode", "2 apps look like deadweight", "Quit all 2", "Preview quit"]) }
    func testThisWeek() throws { try main(.thisWeek, shows: ["Memory freed", "Disk reclaimed", "Learned to quit"]) }
    func testHabits() throws { try main(.habits, shows: ["Avg / day", "Notion"]) }
    /// Its answers used to be pushed out by a busy day of apps opening and closing, leaving it blank.
    func testActivityLog() throws { try main(.activity, shows: ["Show apps opening", "You quit Spotify", "You kept Notion"]) }
    /// With a clean waiting to be undone, its bar sits above the log. The page once drew blank here, and in the
    /// app the sidebar and header were pushed out of view: the bar's text was forced to its full height.
    func testActivityLogWithACleanToUndo() throws {
        model.lastAutoClean = AutoCleanUndo(date: now.addingTimeInterval(-240), title: "Freed 626.9 MB of memory and 11.32 GB of disk",
                                            body: "Quit Headshot Generator (idle, marked deadweight); moved 22 old project build folders to the Trash.",
                                            trashed: [], quit: [])
        try main(.activity, shows: ["Automatic clean", "Undo", "Show apps opening", "You quit Spotify"])
    }
    func testModel() throws { try main(.model, shows: ["Your answers", "40", "Right on answers", "Recent answers"]) }

    func testMenuBarPanel() throws { try page("menu-bar", MenuBarView(), shows: ["Spotify", "Slack", "Quit all 2", "Quit any app", "Preview quit"]) }
    /// On a call, the panel says why RamClean has gone quiet.
    func testMenuBarSaysQuestionsAreHeld() throws {
        model.heldForCall = "Zoom"
        try page("menu-bar-held", MenuBarView(), shows: ["Holding questions while Zoom uses the microphone", "Spotify"])
    }

    /// With more builds than the limit, the panel can pause the newest ones, really stopping them.
    func testMenuBarPausesBuilds() throws {
        // Not changed here: that would start a real check, and pausing would reach this Mac's own builds.
        let limit = Int(model.prefs.maxBuildsAtOnce)
        var stand: [Process] = []
        defer { for p in stand { kill(p.processIdentifier, SIGCONT); p.terminate() } }
        for _ in 0..<(limit + 2) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep"); p.arguments = ["300"]
            try p.run()
            stand.append(p)
            usleep(20_000) // so each has a later start time
        }
        let pids = stand.map(\.processIdentifier)
        let jobs = pids.map { BuildJob(pid: $0, tool: "make", cpuPercent: 90) }
        model.show(builds: Array(jobs.prefix(limit)))
        XCTAssertEqual(model.extraBuilds, 0)
        model.show(builds: jobs)
        try page("menu-bar-builds", MenuBarView(), shows: ["Pause 2 builds over your limit of \(limit)"])
        XCTAssertGreaterThan(try orangePixels(), 5_000, "the button is filled orange, not red or grey")

        model.show(builds: jobs) // only these, whatever else is running
        XCTAssertEqual(model.stopExtraBuilds(now: Date())?.map(\.pid), Array(pids.dropFirst(limit)), "the oldest keep going")
        XCTAssertEqual(pids.map(Self.isStopped), jobs.indices.map { $0 >= limit })
        XCTAssertEqual(model.extraBuilds, 0)
        try page("menu-bar-paused", MenuBarView(), shows: ["Resume 2 paused builds"])
    }

    private static func isStopped(_ pid: Int32) -> Bool {
        var info = proc_bsdinfo()
        // The kernel may take a moment to stop it.
        for _ in 0..<50 {
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return false }
            if info.pbi_status == UInt32(SSTOP) { return true }
            usleep(10_000)
        }
        return false
    }

    func testWhatToQuit() throws { try page("memory", AppRecommendations(panel: .memory), shows: ["Spotify", "Slack"]) }
    func testWhatToClear() throws {
        try page("disk", DiskRecommendations(), shows: ["Grew since", "webapp", "8.38 GB", "Where to win space", "Docker build cache", "npm cache"])
    }
    func testFeedback() throws { try page("feedback", FeedbackView(), shows: ["Feedback"]) }
    func testSetup() throws { try page("setup", SetupView(), shows: ["Set up RamClean", "Notifications"]) }
    func testSettings() throws {
        for (tab, word) in [(SettingsTab.general, "Clean up automatically"), (.thresholds, "memory"), (.protection, "keep"), (.data, "Clear habit history")] {
            model.settingsTab = tab
            try page("settings-\(tab)", SettingsView(), shows: [word])
        }
    }

    /// The check itself: an empty page has to fail it.
    func testABlankPageIsNoticed() throws { XCTAssertEqual(try read("blank", Color.white.frame(width: 400, height: 300)), "") }

    // MARK: Sample data

    private func assessment(_ name: String, _ verdict: Verdict, gb: UInt64) -> Assessment {
        let id = "sample.\(name.lowercased())"
        let group = AppGroup(id: "/Applications/\(name).app", kind: .app, name: name, bundleID: id, bundlePath: "/Applications/\(name).app",
                             mainPID: 99_999, pids: [99_999], memoryBytes: gb << 30, cpuPercent: 1, hostedCommands: [], hostedCPUPercent: 0)
        return Assessment(group: group, features: features(id, idle: 300), score: verdict == .deadweight ? 0.9 : 0.1, usedModel: true,
                          verdict: verdict, cpuAverage: 1)
    }

    private func features(_ id: String, idle: Double) -> FeatureVector {
        FeatureVector(bundleID: id, memoryMB: 900, cpuPercent: 1, minutesSinceActive: idle, foregroundMinutesToday: 0, avgDailyMinutes14d: 1,
                      daysUsed14d: 1, launches7d: 1, hourOfDay: 14, isWeekend: 0, playingAudio: 0, timesKept: 0, timesQuit: 0)
    }

    private func writeSampleData() {
        let store = HabitStore(directory: dir)
        store.creditForeground(key: "sample.notion", name: "Notion", seconds: 3000, at: now)
        store.recordDecision(.quitBySuggestion, key: "sample.spotify", name: "Spotify", detail: "From the menu bar", bytes: 2 << 30, at: now.addingTimeInterval(-3000))
        store.recordDecision(.kept, key: "sample.notion", name: "Notion", at: now.addingTimeInterval(-2900))
        for i in 0..<600 { store.log(i % 2 == 0 ? .launched : .terminated, key: "sample.build", name: "Build", at: now.addingTimeInterval(Double(i) - 2800)) }
        store.save(now: now)

        let answers = DeadweightModel(directory: dir)
        for i in 0..<20 {
            let at = now.addingTimeInterval(Double(i) * 60 - 9000)
            answers.add(TrainingExample(date: at, features: features("a\(i)", idle: 600), label: .deadweight, source: "window"))
            answers.add(TrainingExample(date: at, features: features("b\(i)", idle: 16), label: .keep, source: "window"))
        }
        answers.train()

        var sizes = FolderSizeLog()
        sizes.add(FolderSizes(date: now.addingTimeInterval(-86_400), free: 50 * gb, folders: ["/Users/me/webapp": gb]))
        sizes.add(FolderSizes(date: now, free: 40 * gb, folders: ["/Users/me/webapp": 10 * gb]))
        sizes.save(to: dir.appendingPathComponent("folder-sizes.json"))
        let report = DiskReport(items: [
            DiskItem(name: "npm cache", path: "/Users/me/.npm", bytes: 3 * gb, kind: .cache, reason: "Downloads again", canTrash: true),
            DiskItem(name: "Docker build cache", path: "/Users/me/vms", bytes: 2 * gb, kind: .cache, reason: "Saved build steps", canTrash: false,
                     cleanupCommand: ["/usr/local/bin/docker", "builder", "prune", "--all", "--force"], part: "build-cache"),
        ], scannedAt: now)
        try? HabitStore.encoder.encode(report).write(to: dir.appendingPathComponent("disk-report.json"))
    }

    // MARK: Reading a page

    private func main(_ section: SidebarItem, shows words: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        model.requestedSection = section
        try page(section.rawValue, MainView().frame(width: 1100, height: 760), shows: words, file: file, line: line)
    }

    private func page(_ name: String, _ view: some View, shows words: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        let text = try read(name, view, until: { Self.missing(words, in: $0).isEmpty })
        for w in Self.missing(words, in: text) { XCTFail("“\(w)” isn't on \(name). It reads: \(text)", file: file, line: line) }
    }

    private static func missing(_ words: [String], in text: String) -> [String] {
        let plain = letters(text)
        return words.filter { !plain.contains(letters($0)) }
    }

    /// Letters and digits only: the reader isn't exact about spaces and dots.
    private static func letters(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// The picture on a white page: parts of a view are see-through, and would read as black on black.
    private static func onWhite(_ rep: NSBitmapImageRep) -> CGImage? {
        guard let image = rep.cgImage,
              let page = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let all = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        page.setFillColor(.white)
        page.fill(all)
        page.draw(image, in: all)
        return page.makeImage()
    }

    /// Draws the view in a window that's never shown, and reads the picture. Looks again for up to
    /// 30 seconds until `done`: on a busy Mac a page can still be loading at first.
    private func read(_ name: String, _ view: some View, until done: (String) -> Bool = { _ in true }) throws -> String {
        let host = NSHostingView(rootView: view.environmentObject(model!))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        let giveUp = Date().addingTimeInterval(30)
        while true {
            // Time for lists to fill and `.task`s to finish.
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
            let text = try picture(name, host)
            if done(text) || Date() > giveUp { return text }
        }
    }

    /// How much of the last picture is the Pause button's orange.
    private func orangePixels() throws -> Int {
        let rep = try XCTUnwrap(lastPicture), data = try XCTUnwrap(rep.bitmapData)
        var count = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                let p = data + y * rep.bytesPerRow + x * rep.samplesPerPixel
                if p[0] > 230, (130...190).contains(p[1]), p[2] < 90 { count += 1 }
            }
        }
        return count
    }

    private func picture(_ name: String, _ host: NSView) throws -> String {
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        // Twice the size, whatever the screen, so small text is readable.
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        lastPicture = rep
        if let folder = ProcessInfo.processInfo.environment["KEEP_PAGES"] {
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: XCTUnwrap(Self.onWhite(rep))).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " | ")
    }
}
