import Foundation

/// How big the folders that tend to fill a disk were at one moment.
public struct FolderSizes: Codable, Equatable, Sendable {
    public var date: Date
    /// Free space then.
    public var free: Int64
    /// Folders of `minimum` and up, to `maxDepth` below each root.
    public var folders: [String: Int64]

    public init(date: Date, free: Int64, folders: [String: Int64]) { self.date = date; self.free = free; self.folders = folders }

    static let minimum: Int64 = 100_000_000
    static let maxDepth = 6
    /// Opening the Contacts folder makes macOS ask for your contacts.
    private static let contacts = "AddressBook"

    /// Where disk space tends to go: your folders, developer data, app data and temporary files. Not
    /// other apps' containers, photos or cloud drives, which macOS would ask about; nor Desktop,
    /// Documents and Downloads unless `includeProtected`.
    public static func roots(home: URL = FileManager.default.homeDirectoryForCurrentUser, includeProtected: Bool) -> [String] {
        var skip: Set<String> = ["Library", "Pictures", "Music", "Movies", ".Trash"]
        if !includeProtected { skip.formUnion(["Desktop", "Documents", "Downloads"]) }
        // A link in the home folder is usually a cloud drive.
        let own = ((try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []).filter {
            !skip.contains($0) && (try? FileManager.default.destinationOfSymbolicLink(atPath: home.path + "/" + $0)) == nil
        }
        let library = (["Caches", "Developer", "Application Support", "Logs"] + (includeProtected ? ["Containers/com.docker.docker/Data/vms"] : []))
            .map { "Library/\($0)" }
        return (own + library).map { home.appendingPathComponent($0).path } + [DiskScanner.realPath(NSTemporaryDirectory()), "/private/tmp"]
    }

    /// Nobody waits for this reading, so it leaves the other cores to you.
    public static let workers = 2

    /// Adds up every folder under `roots`. Reads a whole home folder, so give it a background thread.
    /// Installed packages and git data keep the size in `known` while they haven't changed.
    /// `pace` is called before each folder and may wait (`OverloadPacer`).
    public static func measure(_ roots: [String], free: Int64, known: inout PackageSizes, now: Date = Date(),
                               workers: Int = FolderSizes.workers, pace: () -> Void = {}) -> FolderSizes {
        let lock = NSLock(), before = known
        var own: [String: Int64] = [:]
        var fresh = PackageSizes(), unread: [(path: String, depth: Int, modified: Double)] = []
        // Call with the lock held. Deeper folders count toward the one at `maxDepth`.
        func add(_ bytes: Int64, to path: String, depth: Int) {
            if bytes > 0 { own[depth <= maxDepth ? path : ancestor(path, levels: depth - maxDepth), default: 0] += bytes }
        }
        DiskScanner.walkFolders(roots, workers: workers, isCancelled: { false }, visit: { _, path, depth, fd, buf in
            pace()
            var sum: Int64 = 0, subdirs: [String] = [], packages: [String] = []
            DiskScanner.forEachEntry(fd, buffer: buf) { name, type, allocated in
                sum += allocated
                guard type == VDIR.rawValue, strcmp(name, contacts) != 0 else { return }
                let name = String(cString: name)
                if PackageSizes.names.contains(name) { packages.append(path + "/" + name) } else { subdirs.append(path + "/" + name) }
            }
            let found = packages.map { ($0, PackageSizes.modified($0)) }
            lock.lock(); defer { lock.unlock() }
            add(sum, to: path, depth: depth)
            for (package, modified) in found {
                if let entry = before.size(of: package, modified: modified, now: now) {
                    fresh.entries[package] = entry
                    add(entry.bytes, to: package, depth: depth + 1)
                } else {
                    unread.append((package, depth + 1, modified))
                }
            }
            return subdirs
        })
        // The new and changed ones, each as a whole: what's inside them isn't worth naming.
        var sums = [Int64](repeating: 0, count: unread.count)
        DiskScanner.walkFolders(unread.map(\.path), workers: workers, isCancelled: { false }, visit: { i, path, _, fd, buf in
            pace()
            var sum: Int64 = 0, subdirs: [String] = []
            DiskScanner.forEachEntry(fd, buffer: buf) { name, type, allocated in
                sum += allocated
                if type == VDIR.rawValue { subdirs.append(path + "/" + String(cString: name)) }
            }
            lock.lock(); sums[i] += sum; lock.unlock()
            return subdirs
        })
        for (p, bytes) in zip(unread, sums) {
            add(bytes, to: p.path, depth: p.depth)
            fresh.entries[p.path] = .init(bytes: bytes, modified: p.modified, measured: now)
        }
        known = fresh
        var totals: [String: Int64] = [:]
        let tops = Set(roots)
        for (path, bytes) in own {
            var p = path
            while true {
                totals[p, default: 0] += bytes
                if tops.contains(p) || p.count <= 1 { break }
                p = ancestor(p, levels: 1)
            }
        }
        return FolderSizes(date: now, free: free, folders: totals.filter { $0.value >= minimum })
    }

    static func ancestor(_ path: String, levels: Int) -> String {
        var p = path[...]
        for _ in 0..<levels { p = p.lastIndex(of: "/").map { p[..<$0] } ?? "" }
        return String(p)
    }
}

/// Sizes of installed packages and git data, nearly half the files in a developer's home folder. They're
/// replaced or added to as a whole, which changes the folder's own date, so while that's the same so
/// is the size. Other folders are always read: a log or disk image grows without a trace on its folder.
public struct PackageSizes: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var bytes: Int64
        /// The folder's own date, from just before it was read.
        var modified: Double
        var measured: Date
    }
    var entries: [String: Entry] = [:]

    static let names: Set<String> = ["node_modules", "site-packages", ".git"]
    /// Read again after this long anyway.
    static let maxAge: TimeInterval = 7 * 86_400

    public init() {}

    public init(contentsOf url: URL) {
        self = (try? Data(contentsOf: url)).flatMap { try? HabitStore.decoder.decode(Self.self, from: $0) } ?? Self()
    }

    public func save(to url: URL) {
        if let data = try? HabitStore.encoder.encode(self) { SafeFile.replace(url, with: data) }
    }

    func size(of path: String, modified: Double, now: Date) -> Entry? {
        guard let e = entries[path], e.modified == modified, (0..<Self.maxAge).contains(now.timeIntervalSince(e.measured)) else { return nil }
        return e
    }

    static func modified(_ path: String) -> Double {
        var st = stat()
        return lstat(path, &st) == 0 ? Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9 : 0
    }
}

/// What grew between two measurements.
public struct DiskGrowth: Equatable, Sendable {
    public struct Item: Equatable, Sendable, Identifiable {
        public var path: String
        public var bytes: Int64
        public var id: String { path }

        /// Enough of the path to recognise it: "webapp › node_modules".
        public var name: String { path.split(separator: "/").suffix(2).joined(separator: " › ") }
    }
    public var since: Date
    public var items: [Item]

    static let minimum: Int64 = 500_000_000

    /// The most specific folders that explain the growth, biggest first: "~/Library" growing by 9 GB
    /// because of one build folder names the build folder.
    public static func between(_ old: FolderSizes, _ new: FolderSizes) -> DiskGrowth {
        var grown: [String: Int64] = [:]
        for (path, bytes) in new.folders {
            let by = bytes - (old.folders[path] ?? 0)
            if by >= minimum { grown[path] = by }
        }
        let children = Dictionary(grouping: grown.keys) { FolderSizes.ancestor($0, levels: 1) }
        var items: [Item] = []
        func explain(_ path: String) {
            let inside = children[path] ?? []
            // Go deeper only when the folders inside account for most of it.
            if inside.reduce(Int64(0), { $0 + grown[$1]! }) * 10 >= grown[path]! * 7 { inside.forEach(explain) } else { items.append(Item(path: path, bytes: grown[path]!)) }
        }
        grown.keys.filter { grown[FolderSizes.ancestor($0, levels: 1)] == nil }.forEach(explain)
        return DiskGrowth(since: old.date, items: items.sorted { ($0.bytes, $1.path) > ($1.bytes, $0.path) })
    }
}

/// The last week of measurements, in `folder-sizes.json`.
public struct FolderSizeLog: Codable, Equatable, Sendable {
    public private(set) var entries: [FolderSizes] = []

    public init() {}

    public init(contentsOf url: URL) {
        self = SafeFile.load(Self.self, from: url) ?? Self()
    }

    public func save(to url: URL) {
        if let data = try? HabitStore.encoder.encode(self) { SafeFile.replace(url, with: data) }
    }

    static let maxEntries = 12
    static let keep: TimeInterval = 8 * 86_400
    /// Compared with about a day before, so a slow leak and a sudden one both show.
    static let span: TimeInterval = 20 * 3600
    /// Losing this much since the last measurement is worth another look the same day.
    static let suddenLoss: Int64 = 5_000_000_000

    public mutating func add(_ sizes: FolderSizes) {
        entries.append(sizes)
        entries.removeAll { sizes.date.timeIntervalSince($0.date) > Self.keep }
        if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
    }

    /// Once a day, or an hour after the last when space is going fast.
    public func isDue(free: Int64, now: Date) -> Bool {
        guard let last = entries.last else { return true }
        let age = now.timeIntervalSince(last.date)
        return age >= 86_400 || age < 0 || (age >= 3600 && last.free - free >= Self.suddenLoss)
    }

    /// When the newest measurement was taken.
    public var latest: Date? { entries.last?.date }

    /// Nil until there are two measurements.
    public var growth: DiskGrowth? {
        guard let new = entries.last, entries.count >= 2 else { return nil }
        let older = entries.dropLast()
        return DiskGrowth.between(older.last { new.date.timeIntervalSince($0.date) >= Self.span } ?? older[0], new)
    }
}
