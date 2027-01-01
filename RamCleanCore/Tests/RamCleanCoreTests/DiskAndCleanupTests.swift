import XCTest
@testable import RamCleanCore

/// What grew on disk, test builds, apps that are gone, unused apps without a macOS date, and Docker.
final class DiskAndCleanupTests: XCTestCase {
    var dir: URL!
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let gb: Int64 = 1_000_000_000
    func hours(_ h: Double) -> Date { t0.addingTimeInterval(h * 3600) }
    func days(_ d: Double) -> Date { hours(d * 24) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: What grew

    func testGrowthNamesTheFolderThatExplainsIt() {
        let old = FolderSizes(date: t0, free: 50 * gb, folders: ["/h/Library": 20 * gb, "/h/Library/Dev": 10 * gb, "/h/Library/Dev/A": 4 * gb, "/h/code": 5 * gb])
        let new = FolderSizes(date: hours(24), free: 30 * gb, folders: [
            "/h/Library": 32 * gb, "/h/Library/Dev": 21 * gb, "/h/Library/Dev/A": 14 * gb, // nearly all in A
            "/h/code": 9 * gb, "/h/code/x": gb, "/h/code/y": gb, // spread out: code itself
            "/h/new": 2 * gb, "/h/same": gb / 5,
        ])
        let g = DiskGrowth.between(old, new)
        XCTAssertEqual(g.items.map(\.path), ["/h/Library/Dev/A", "/h/code", "/h/new"])
        XCTAssertEqual(g.items.map(\.bytes), [10 * gb, 4 * gb, 2 * gb])
        XCTAssertEqual(g.items[0].name, "Dev › A")
        XCTAssertTrue(DiskGrowth.between(new, old).items.isEmpty, "shrinking isn't growth")
    }

    func testGrowthInTwoFoldersNamesBoth() {
        let g = DiskGrowth.between(FolderSizes(date: t0, free: 0, folders: [:]),
                                   FolderSizes(date: t0, free: 0, folders: ["/h": 9 * gb, "/h/a": 5 * gb, "/h/b": 4 * gb]))
        XCTAssertEqual(g.items.map(\.path), ["/h/a", "/h/b"])
    }

    func testMeasuringAddsUpDeepFoldersOnce() throws {
        let deep = "a/b/c/d/e/f/g/h"
        for path in [deep, "a/b"] {
            let folder = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 60_000_000).write(to: folder.appendingPathComponent("file"))
        }
        let root = DiskScanner.realPath(dir.path)
        let s = measure(root)
        XCTAssertEqual(Double(s.folders[root + "/a"] ?? 0), 120e6, accuracy: 1e6)
        XCTAssertEqual(s.folders[root], s.folders[root + "/a/b"])
        XCTAssertNil(s.folders[root + "/a/b/c"], "under 100 MB")
    }

    func testMeasuringReadsOnlyAFewFoldersAtOnce() throws {
        for i in 0..<40 {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("\(i)/inside"), withIntermediateDirectories: true)
        }
        let lock = NSLock()
        var reading = 0, most = 0, read = 0
        DiskScanner.walkFolders([DiskScanner.realPath(dir.path)], workers: FolderSizes.workers, isCancelled: { false }, visit: { _, path, _, fd, buf in
            lock.lock(); reading += 1; most = max(most, reading); read += 1; lock.unlock()
            var subdirs: [String] = []
            DiskScanner.forEachEntry(fd, buffer: buf) { name, type, _ in
                if type == VDIR.rawValue { subdirs.append(path + "/" + String(cString: name)) }
            }
            usleep(1000)
            lock.lock(); reading -= 1; lock.unlock()
            return subdirs
        })
        XCTAssertEqual(read, 81, "the root, 40 folders and one inside each")
        XCTAssertLessThanOrEqual(most, 2, "it leaves the other cores to you")
    }

    func measure(_ root: String) -> FolderSizes {
        var known = PackageSizes()
        return FolderSizes.measure([root], free: 1, known: &known)
    }

    func testPackagesAreReadAgainOnlyWhenTheyChange() throws {
        let packages = dir.appendingPathComponent("app/node_modules"), inside = packages.appendingPathComponent("a/lib")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try Data(count: 110_000_000).write(to: inside.appendingPathComponent("big"))
        let root = DiskScanner.realPath(dir.path), path = root + "/app/node_modules"
        var known = PackageSizes()
        func size(_ now: Date) -> Double { Double(FolderSizes.measure([root], free: 1, known: &known, now: now).folders[path] ?? 0) / 1e6 }
        XCTAssertEqual(size(t0), 110, accuracy: 1)
        let url = dir.appendingPathComponent("packages.json")
        known.save(to: url)
        XCTAssertEqual(PackageSizes(contentsOf: url), known)

        // Something deep inside changes without the folder's own date: remembered for a week at most.
        try Data(count: 50_000_000).write(to: inside.appendingPathComponent("more"))
        XCTAssertEqual(size(days(1)), 110, accuracy: 1)
        XCTAssertEqual(size(days(8)), 160, accuracy: 1)
        // An install adds to the folder itself: read again at once.
        try FileManager.default.createDirectory(at: packages.appendingPathComponent("b"), withIntermediateDirectories: true)
        try Data(count: 40_000_000).write(to: packages.appendingPathComponent("b/x"))
        XCTAssertEqual(size(days(8.1)), 200, accuracy: 1)
        // Gone: forgotten, and no longer counted.
        try FileManager.default.removeItem(at: packages)
        XCTAssertEqual(size(days(8.2)), 0)
        XCTAssertEqual(known, PackageSizes())
    }

    func testMeasuringStaysOutOfPrivateFolders() throws {
        let fm = FileManager.default
        for f in ["code", "Pictures", "Documents", "Library/Application Support/AddressBook"] {
            try fm.createDirectory(at: dir.appendingPathComponent(f), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(atPath: dir.path + "/Drive", withDestinationPath: "/tmp")
        try Data(count: 120_000_000).write(to: dir.appendingPathComponent("Library/Application Support/AddressBook/people"))
        func names(_ all: Bool) -> [String] {
            FolderSizes.roots(home: dir, includeProtected: all).filter { $0.hasPrefix(dir.path) }.map { String($0.dropFirst(dir.path.count + 1)) }.sorted()
        }
        XCTAssertEqual(names(false), ["Library/Application Support", "Library/Caches", "Library/Developer", "Library/Logs", "code"])
        XCTAssertTrue(names(true).contains("Documents"))
        XCTAssertFalse(names(true).contains("Pictures"))
        XCTAssertTrue(measure(DiskScanner.realPath(dir.path + "/Library/Application Support")).folders.isEmpty)
    }

    func testMeasuresDailyAndSoonerWhenSpaceGoesFast() {
        var log = FolderSizeLog()
        XCTAssertTrue(log.isDue(free: 50 * gb, now: t0))
        XCTAssertNil(log.growth)
        log.add(FolderSizes(date: t0, free: 50 * gb, folders: ["/a": gb]))
        XCTAssertNil(log.growth, "nothing to compare with")
        XCTAssertFalse(log.isDue(free: 48 * gb, now: hours(3)))
        XCTAssertFalse(log.isDue(free: 40 * gb, now: hours(0.5)))
        XCTAssertTrue(log.isDue(free: 44 * gb, now: hours(3)))
        XCTAssertTrue(log.isDue(free: 50 * gb, now: hours(24)))
        // Compared with about a day before, not with an hour ago.
        log.add(FolderSizes(date: hours(23), free: 40 * gb, folders: ["/a": 9 * gb]))
        log.add(FolderSizes(date: hours(24), free: 39 * gb, folders: ["/a": 10 * gb]))
        XCTAssertEqual(log.growth?.items.first?.bytes, 9 * gb)
        XCTAssertEqual(log.growth?.since, t0)
        let url = dir.appendingPathComponent("sizes.json")
        log.save(to: url)
        XCTAssertEqual(FolderSizeLog(contentsOf: url), log)
        log.add(FolderSizes(date: days(20), free: 0, folders: [:]))
        XCTAssertEqual(log.entries.count, 1, "over a week old")
    }

    func testDiskAlertNamesWhatGrew() {
        let s = SystemSnapshot(totalMemory: 1, usedMemory: 0, swapUsed: 0, pressure: .normal, cpuPercent: 0, diskTotal: 100 * gb, diskFree: 5 * gb)
        let growth = DiskGrowth(since: t0, items: [.init(path: "/h/app/build", bytes: 9 * gb)])
        XCTAssertTrue(AlertRecommender.disk(s, nil, growth: growth).body.contains("Grew most lately: app › build (+9 GB)"))
        XCTAssertFalse(AlertRecommender.disk(s, nil).body.contains("Grew"))
    }

    // MARK: Test builds

    func testBuildOutputIsRecognised() {
        for p in ["/Users/x/code/app/build/v14/Margin.app", "/Users/x/a/.build/debug/Tool", "/Users/x/Library/Developer/Xcode/DerivedData/A/Build/Products/Debug/A.app",
                  "/Users/x/p/node_modules/electron/dist/Electron.app", "/private/tmp/T.app"] {
            XCTAssertTrue(TestBuild.isOne(path: p), p)
        }
        for p in ["/Applications/Margin.app", "/Applications/build/A.app", "/Users/x/Applications/Path Finder.app", "/Users/x/Desktop/Build.app", "/System/Applications/Mail.app", "com.example.build"] {
            XCTAssertFalse(TestBuild.isOne(path: p), p)
        }
        XCTAssertFalse(TestBuild.isOne(path: nil))
    }

    func answer(_ key: String, _ source: String) -> TrainingExample {
        let f = FeatureVector(bundleID: key, memoryMB: 1, cpuPercent: 0, minutesSinceActive: 1, foregroundMinutesToday: 0, avgDailyMinutes14d: 0,
                              daysUsed14d: 0, launches7d: 0, hourOfDay: 0, isWeekend: 0, playingAudio: 0, timesKept: 0, timesQuit: 0)
        return TrainingExample(date: t0, features: f, label: .keep, source: source)
    }

    func testCleanupDropsAnswersFromTestBuildsButNotTappedOnes() {
        let model = DeadweightModel(directory: dir)
        for a in [answer("/u/app/build/A.app", ManualQuit.source), answer("/u/app/build/A.app", "window"), answer("busy.dev", ManualQuit.reopenedSource),
                  answer("busy.dev", "regret"), answer("normal", ManualQuit.source)] { model.add(a) }
        XCTAssertEqual(model.removeTestBuilds { key, _ in key == "busy.dev" ? 10 : 9 }, 2)
        XCTAssertEqual(DeadweightModel(directory: dir).examples.map(\.source), ["window", "regret", ManualQuit.source])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("training-before-test-build-cleanup.jsonl").path))
    }

    // MARK: Apps that are gone

    func testOnlyIdleAppsAreOfferedToForget() {
        let store = HabitStore(directory: dir, now: t0)
        store.markActive(key: "old", name: "Old", at: t0)
        store.markActive(key: "/u/app/build/A.app", name: "A", at: days(20))
        store.markActive(key: "recent", name: "Recent", at: days(20))
        store.markActive(key: "opened", name: "Opened", at: t0)
        store.recordLaunch(key: "opened", name: "Opened", at: days(25))
        XCTAssertEqual(Set(store.idleApps(now: days(31))), ["old", "/u/app/build/A.app"])
        XCTAssertEqual(store.launches(of: "opened", on: days(25)), 1)
        store.forgetGone(["old", "never seen"])
        store.save(now: days(31))
        XCTAssertNil(HabitStore(directory: dir).habits["old"])
        XCTAssertNotNil(HabitStore(directory: dir).habits["recent"])
    }

    // MARK: Unused apps

    func testUnusedAppsAreFoundWithoutADateFromMacOS() throws {
        func app(_ name: String, agent: Bool = false, madeDaysAgo: Double = 400) throws {
            let c = dir.appendingPathComponent("Apps/\(name).app/Contents")
            try FileManager.default.createDirectory(at: c, withIntermediateDirectories: true)
            var plist: [String: Any] = ["CFBundleIdentifier": "x.\(name)", "CFBundlePackageType": "APPL"]
            if agent { plist["LSUIElement"] = true }
            try (plist as NSDictionary).write(to: c.appendingPathComponent("Info.plist"))
            try Data(count: 100_000).write(to: c.appendingPathComponent("data"))
            let bundle = c.deletingLastPathComponent()
            try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-madeDaysAgo * 86_400)], ofItemAtPath: bundle.path)
        }
        try app("Forgotten"); try app("UsedLately"); try app("UsedLongAgo"); try app("MenuBar", agent: true)
        let now = Date()
        func ago(_ d: Double) -> Date { now.addingTimeInterval(-d * 86_400) }
        var sc = DiskScanner(home: dir)
        sc.appFolders = [dir.appendingPathComponent("Apps")]
        sc.appLastUsed = { _ in nil }
        sc.minAppBytes = 0
        XCTAssertTrue(sc.unusedApps(isCancelled: { false }).isEmpty, "no record at all")
        sc.appRecord = AppRecord(habits: ["x.UsedLately": ago(5), "x.UsedLongAgo": ago(120)], watchingSince: ago(200),
                                 background: BackgroundAppLog(since: ago(10)))
        // Just copied into the folder, so none has been there 90 days: only the one seen long ago counts.
        XCTAssertEqual(sc.unusedApps(isCancelled: { false }).map(\.name), ["UsedLongAgo"])
        // Months later, with nothing opened since. The menu bar app has only been watched for 85 days.
        sc.now = now.addingTimeInterval(75 * 86_400)
        XCTAssertFalse(sc.unusedApps(isCancelled: { false }).map(\.name).contains("MenuBar"))
        sc.now = now.addingTimeInterval(95 * 86_400)
        let later = sc.unusedApps(isCancelled: { false })
        XCTAssertEqual(Set(later.map(\.name)), ["Forgotten", "UsedLately", "UsedLongAgo", "MenuBar"])
        XCTAssertTrue(later.first { $0.name == "Forgotten" }!.reason.contains("hasn't seen it open"))
        XCTAssertNil(later.first { $0.name == "Forgotten" }!.lastOpened)
        // macOS's own date still counts, unless RamClean saw it later.
        sc.appLastUsed = { _ in ago(100) }
        sc.now = now
        XCTAssertEqual(Set(sc.unusedApps(isCancelled: { false }).map(\.name)), ["Forgotten", "UsedLongAgo", "MenuBar"])
    }

    func testBackgroundAppsAreNotedOnceADay() {
        let url = dir.appendingPathComponent("b.json")
        var log = BackgroundAppLog(contentsOf: url, now: t0)
        XCTAssertTrue(log.note(["a"], at: hours(1)))
        XCTAssertFalse(log.note(["a"], at: hours(9)))
        XCTAssertTrue(log.note(["a", "b"], at: hours(26)))
        log.save(to: url)
        XCTAssertEqual(BackgroundAppLog(contentsOf: url, now: days(9)), log)
    }

    // MARK: Docker

    /// Lines from Docker 20.10 on the owner's Mac.
    let df = """
    {"Active":"11","Reclaimable":"12.78GB (59%)","Size":"21.32GB","TotalCount":"29","Type":"Images"}
    {"Active":"14","Reclaimable":"26.32MB (60%)","Size":"43.72MB","TotalCount":"17","Type":"Containers"}
    {"Active":"8","Reclaimable":"66.17MB (1%)","Size":"6.109GB","TotalCount":"10","Type":"Local Volumes"}
    {"Active":"0","Reclaimable":"2.606GB","Size":"2.606GB","TotalCount":"45","Type":"Build Cache"}
    """

    func testDockerSpaceIsRead() {
        XCTAssertEqual(DockerSpace.parse(df), .init(buildCache: 2_606_000_000, unusedImages: 12_780_000_000))
        XCTAssertNil(DockerSpace.parse("Cannot connect to the Docker daemon at unix:///var/run/docker.sock."))
        XCTAssertEqual(DockerSpace.bytes("0B"), 0)
        XCTAssertEqual(DockerSpace.bytes("1.5kB"), 1500)
        XCTAssertNil(DockerSpace.bytes("lots"))
    }

    func testDockerCleanupsAreListedAndNeverTouchContainersOrVolumes() throws {
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Library/Containers/com.docker.docker/Data/vms"), withIntermediateDirectories: true)
        var sc = DiskScanner(home: dir)
        sc.toolPath = { $0 == "docker" ? "/usr/local/bin/docker" : nil }
        sc.dockerUsage = { _ in DockerSpace.parse(self.df) }
        let items = sc.dockerItems()
        XCTAssertEqual(items.map(\.cleanupCommandText), ["docker builder prune --all --force", "docker image prune --all --force"])
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
        XCTAssertTrue(items.allSatisfy { !$0.canTrash })
        XCTAssertEqual(DiskReport(items: items, scannedAt: t0).commandBytes, 15_386_000_000)
        sc.dockerUsage = { _ in nil }
        XCTAssertTrue(sc.dockerItems().isEmpty, "not running")
    }
}
