import os
import AppKit
import RamCleanCore

/// Disk scans, moving things to the Trash or off this Mac, and putting them back.
extension AppModel {
    /// Scans in the background; the UI shows `diskScanStep` until it's done.
    /// `byUser` is true when you opened the Disk list or pressed Rescan: only then may the scan
    /// read Desktop, Documents and Downloads for the first time, since that can raise a macOS
    /// permission prompt that would otherwise stall a background scan until someone answers it.
    /// `fresh` (the Rescan button) measures every folder again instead of reusing remembered sizes.
    func scanDisk(byUser: Bool = true, fresh: Bool = false) {
        guard diskScanStep == nil else { return }
        sizeCache.reuse = !fresh
        scanMemory.reuse = !fresh
        diskScanStep = "starting"
        var scanner = DiskScanner()
        scanner.avoidProtectedFolders = !byUser && !UserDefaults.standard.bool(forKey: Self.scannedProtectedKey)
        scanner.sizeCache = sizeCache
        scanner.scanMemory = scanMemory
        scanner.staleDays = prefs.staleDays
        scanner.activeDays = prefs.activeDays
        scanner.appRecord = AppRecord(habits: habitStore.habits.compactMapValues(\.lastActive),
                                      watchingSince: habitStore.trackingSince, background: backgroundApps)
        let keep = prefs
        scanner.isKept = { keep.matches(keep.alwaysKeep + keep.workTools, $0) }
        scanner.runningAppPaths = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
        // With earlier results on screen, keep showing them until the new scan is done;
        // on a first scan, show results as they arrive.
        let firstScan = diskReport == nil
        // Results stream in per folder; redraw at most 4 times a second so the list stays smooth.
        let lastPublish = NSLock()
        var publishedAt = Date.distantPast
        DispatchQueue.global(qos: .utility).async {
            let report = scanner.scan(progress: { step, found in
                lastPublish.lock()
                let due = Date().timeIntervalSince(publishedAt) >= 0.25
                if due { publishedAt = Date() }
                lastPublish.unlock()
                guard due else { return }
                let partial = DiskReport(items: found.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }, scannedAt: Date())
                DispatchQueue.main.async {
                    self.diskScanStep = step
                    if firstScan && !found.isEmpty { self.diskReport = partial }
                }
            })
            DispatchQueue.main.async {
                if byUser { UserDefaults.standard.set(true, forKey: Self.scannedProtectedKey) }
                self.diskReport = report
                self.saveDiskReport()
                self.diskScanStep = nil
                self.lastTrashed = nil
                let waiters = self.scanWaiters
                self.scanWaiters = []
                waiters.forEach { $0(report) }
                if self.diskAlertWaitingForScan, let s = self.system {
                    self.diskAlertWaitingForScan = false
                    self.sendAlert(AlertRecommender.disk(s, report, growth: self.diskGrowth))
                }
                // A scan's working memory is freed now, but malloc would keep the pages: each scan
                // left ~5–13 MB on RamClean's footprint until they're handed back (2026-12-07).
                DispatchQueue.global(qos: .background).async { MemoryFootprint.returnFreePages() }
            }
        }
    }

    /// Set once you've run a scan yourself, so macOS has already asked about Desktop and the like.
    static let scannedProtectedKey = "RamCleanScannedProtectedFolders"

    /// Measures where the disk space is once a day, and again when a lot goes at once, so an alert
    /// can name what grew (`FolderSizeLog`). Takes minutes on a big home folder: it reads two
    /// folders at a time to leave the Mac free, and at background priority macOS held its disk reads
    /// back so much that it took over half an hour. Put off, or paused part-way, while the Mac is overloaded.
    func measureFoldersIfDue(free: Int64, now: Date) {
        guard !measuringFolders else { return }
        guard folderSizes.isDue(free: free, now: now) else { measureDueSince = nil; return }
        let dueSince = measureDueSince ?? now
        measureDueSince = dueSince
        guard MeasureStart.isAllowed(overloaded: overload.isOverloaded, dueSince: dueSince, now: now) else { return }
        measureDueSince = nil
        measuringFolders = true
        let roots = FolderSizes.roots(includeProtected: UserDefaults.standard.bool(forKey: Self.scannedProtectedKey))
        let packagesURL = dataDirectory.appendingPathComponent("package-sizes.json")
        DispatchQueue.global(qos: .utility).async {
            let start = Date(), pacer = OverloadPacer()
            // Only in memory while measuring.
            let sizes = autoreleasepool {
                var known = PackageSizes(contentsOf: packagesURL)
                let sizes = FolderSizes.measure(roots, free: free, known: &known, now: now, pace: pacer.pace)
                known.save(to: packagesURL)
                return sizes
            }
            Logger(subsystem: "com.amalmehta.RamClean", category: "disk").notice("Measured folders in \(Int(Date().timeIntervalSince(start))) s, \(Int(pacer.waited)) s of it waiting out an overload")
            MemoryFootprint.returnFreePages()
            DispatchQueue.main.async {
                self.measuringFolders = false
                self.folderSizes.add(sizes)
                self.folderSizes.save(to: self.dataDirectory.appendingPathComponent("folder-sizes.json"))
                self.diskGrowth = self.folderSizes.growth
            }
        }
    }

    /// Moves an item to the Trash (recoverable until you empty it). Returns an error message on failure.
    func moveToTrash(_ item: DiskItem, done: @escaping (String?) -> Void) {
        guard item.canTrash else { done("RamClean doesn't remove this one itself."); return }
        moveToTrash([item], done: done)
    }

    /// What these apps leave in ~/Library, as items that can go to the Trash with them. Skips an app
    /// that has another copy on this Mac, which would still be using them.
    func leftovers(of items: [DiskItem]) -> [DiskItem] {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        return items.filter { $0.kind == .unusedApp }.flatMap { app -> [DiskItem] in
            let url = URL(fileURLWithPath: app.path)
            guard let id = Bundle(url: url)?.bundleIdentifier, Self.runningApps(id).isEmpty,
                  !NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id).contains(where: {
                      $0.resolvingSymlinksInPath() != url.resolvingSymlinksInPath() && !$0.path.contains("/.Trash/")
                  }) else { return [] }
            return AppLeftovers.find(bundleID: id, appName: app.name, library: library).map {
                DiskItem(name: "\(app.name) › \($0.lastPathComponent)", path: $0.path, bytes: nil, kind: .leftover,
                         reason: "Left by \(app.name)")
            }
        }
    }

    /// Moves several items to the Trash off the main thread, so a big batch doesn't freeze the
    /// window, then logs them and remembers them for Undo. Calls back on the main thread with a
    /// message naming any that failed, or nil.
    func moveToTrash(_ items: [DiskItem], done: @escaping (String?) -> Void) {
        trash(items) { _, failures in done(failures.isEmpty ? nil : failures.joined(separator: "\n")) }
    }

    /// The work behind Move to Trash; calls back with what went (and where) and what failed.
    /// `automatic`: an automatic clean's move, logged as such so the Activity Log says who did it.
    func trash(_ items: [DiskItem], automatic: Bool = false,
                       done: @escaping (_ moved: [TrashedItem], _ failures: [String]) -> Void) {
        let items = items.filter { $0.canTrash && !trashingPaths.contains($0.path) }
        guard !items.isEmpty, allowed("Moving files to the Trash") else { done([], []); return }
        trashingPaths.formUnion(items.map(\.path))
        DispatchQueue.global(qos: .userInitiated).async {
            var moved: [TrashedItem] = [], failures: [String] = []
            var stayed: [String] = [] // apps that couldn't go: their data stays with them
            for item in items where !(item.kind == .leftover && stayed.contains { item.name.hasPrefix("\($0) › ") }) {
                var inTrash: NSURL?
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: &inTrash)
                    moved.append(TrashedItem(item: item, inTrash: (inTrash as URL?) ?? URL(fileURLWithPath: item.path)))
                } catch {
                    failures.append("\(item.name): \(error.localizedDescription)")
                    if item.kind == .unusedApp { stayed.append(item.name) }
                }
            }
            DispatchQueue.main.async {
                self.trashingPaths.subtract(items.map(\.path))
                if !moved.isEmpty {
                    let bytes = moved.reduce(Int64(0)) { $0 + max(0, $1.item.bytes ?? 0) }
                    for m in moved {
                        self.habitStore.log(automatic ? .autoTrashed : .movedToTrash, key: "disk", name: m.item.name,
                                            detail: "\(Format.bytes(UInt64(max(0, m.item.bytes ?? 0)))) · \(m.item.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))",
                                            bytes: UInt64(max(0, m.item.bytes ?? 0)), at: Date())
                    }
                    let ids = Set(moved.map(\.item.id))
                    self.diskReport?.items.removeAll { ids.contains($0.id) }
                    self.diskReport?.trashChanged(by: bytes, trashPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").path)
                    self.lastTrashed = (moved, bytes)
                    self.saveDiskReport()
                    self.refreshEvents()
                    self.tick()
                }
                done(moved, failures)
            }
        }
    }

    /// Puts the last batch back where it was. Items whose old place is taken now stay in the Trash.
    func undoTrash(done: @escaping (String?) -> Void) {
        guard let last = lastTrashed else { done(nil); return }
        lastTrashed = nil
        let failures = putBack(last.items)
        // Anything an automatic clean moved is back now; its Undo keeps only the rest.
        lastAutoClean = lastAutoClean?.without(last.items)
        done(failures.isEmpty ? nil : failures.joined(separator: "\n"))
    }

    /// Moves trashed items back to where they were; returns a line per item that couldn't go back.
    func putBack(_ items: [TrashedItem]) -> [String] {
        var back: [DiskItem] = [], failures: [String] = []
        for m in items {
            do {
                try FileManager.default.moveItem(at: m.inTrash, to: URL(fileURLWithPath: m.item.path))
                back.append(m.item)
                habitStore.log(.putBack, key: "disk", name: m.item.name, detail: "Put back from the Trash",
                               bytes: UInt64(max(0, m.item.bytes ?? 0)), at: Date())
            } catch {
                failures.append("\(m.item.name): \(error.localizedDescription)")
            }
        }
        if !back.isEmpty {
            diskReport?.items += back.filter { $0.kind != .leftover } // never listed by themselves
            diskReport?.trashChanged(by: -back.reduce(Int64(0)) { $0 + max(0, $1.bytes ?? 0) },
                                     trashPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").path)
            saveDiskReport()
            refreshEvents()
            tick()
        }
        return failures
    }

    /// Runs an item's own cleanup command (e.g. `xcrun simctl delete unavailable`) in the background
    /// and logs it. Calls back on the main thread with an error message or nil.
    func runCleanup(_ item: DiskItem, done: @escaping (String?) -> Void) {
        guard let command = item.cleanupCommand, let text = item.cleanupCommandText else {
            done("RamClean doesn't have a command for this one."); return
        }
        guard allowed("Cleaning up") else { done(nil); return }
        cleaningPaths.insert(item.id)
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: String?
            do {
                let result = try ToolRunner.run(command, timeout: 600)
                if result.status != 0 {
                    let tail = result.output.split(separator: "\n").suffix(4).joined(separator: "\n")
                    failure = "\(text) stopped with code \(result.status)." + (tail.isEmpty ? "" : "\n\n\(tail)")
                }
            } catch is ToolRunner.Timeout {
                failure = "\(text) was still running after 10 minutes, so RamClean stopped it."
            } catch {
                failure = error.localizedDescription
            }
            DispatchQueue.main.async {
                self.cleaningPaths.remove(item.id)
                if failure == nil {
                    self.habitStore.log(.cleanedUp, key: "disk", name: item.name,
                                        detail: "\(Format.bytes(UInt64(max(0, item.bytes ?? 0)))) · \(text)",
                                        bytes: UInt64(max(0, item.bytes ?? 0)), at: Date())
                    self.diskReport?.items.removeAll { $0.id == item.id }
                    self.saveDiskReport()
                    self.refreshEvents()
                    self.tick()
                }
                done(failure)
            }
        }
    }

    private func saveDiskReport() {
        guard let r = diskReport, let data = try? HabitStore.encoder.encode(r) else { return }
        try? data.write(to: dataDirectory.appendingPathComponent("disk-report.json"), options: .atomic)
        sizeCache.save(to: dataDirectory.appendingPathComponent("sizes.json"))
        scanMemory.save(to: dataDirectory.appendingPathComponent("scan-memory.json"))
    }

    /// Drives you can move big files to (external and network volumes, not this Mac's own disk).
    static func externalVolumes() -> [(name: String, url: URL, free: Int64)] {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey, .volumeIsBrowsableKey,
                                      .volumeIsReadOnlyKey, .volumeAvailableCapacityKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.volumeIsRootFileSystem != true,
                  v.volumeIsInternal != true, v.volumeIsBrowsable != false, v.volumeIsReadOnly != true else { return nil }
            return (v.volumeName ?? url.lastPathComponent, url, Int64(v.volumeAvailableCapacity ?? 0))
        }
    }

    /// Moves a file off this Mac into `folder` (e.g. an external drive). It's copied, then
    /// removed here only once the copy succeeded. Calls back on the main thread with an error message or nil.
    func move(_ item: DiskItem, to folder: URL, done: @escaping (String?) -> Void) {
        guard allowed("Moving files off this Mac") else { done(nil); return }
        let source = URL(fileURLWithPath: item.path)
        let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).flatMap { $0 }
        if let free, let size = item.bytes, !MovePlan.fits(size: size, free: Int64(free)) {
            done("\(folder.lastPathComponent) only has \(Format.bytes(UInt64(free))) free; \(item.name) needs \(Format.bytes(UInt64(size))).")
            return
        }
        let target = MovePlan.destination(for: source, in: folder) { FileManager.default.fileExists(atPath: $0.path) }
        movingPaths.insert(item.path)
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: String?
            do { try FileManager.default.moveItem(at: source, to: target) } catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                self.movingPaths.remove(item.path)
                if failure == nil {
                    self.habitStore.log(.movedOffMac, key: "disk", name: item.name,
                                        detail: "\(Format.bytes(UInt64(max(0, item.bytes ?? 0)))) → \(target.path)",
                                        bytes: UInt64(max(0, item.bytes ?? 0)), at: Date())
                    self.diskReport?.items.removeAll { $0.id == item.id }
                    self.saveDiskReport()
                    self.refreshEvents()
                    self.tick()
                }
                done(failure)
            }
        }
    }
}
