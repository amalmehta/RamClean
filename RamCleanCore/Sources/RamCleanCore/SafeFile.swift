import Darwin
import Foundation
import os

/// Writing RamClean's files so that a full disk, which is when RamClean matters most, never
/// crashes it or loses what's already saved.
enum SafeFile {
    static let log = Logger(subsystem: "com.amalmehta.RamClean", category: "storage")

    /// Adds `line` and a newline to the end of the file, creating it if needed. All or nothing:
    /// if the write fails part-way the file goes back to its old length, so the next line
    /// doesn't join onto half of this one. (`FileHandle.write(_:)` raises an exception Swift
    /// can't catch when the disk is full.)
    @discardableResult
    static func append(_ line: Data, to url: URL) -> Bool {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return fail("open", url) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return fail("read", url) }
        let data = line + [0x0A]
        var written = 0
        while written < data.count {
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + written, data.count - written) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else {
                let failed = fail("add to", url)
                ftruncate(fd, info.st_size)
                return failed
            }
            written += n
        }
        return true
    }

    /// Replaces the file in one step; the old one stays if this fails.
    @discardableResult
    static func replace(_ url: URL, with data: Data) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log.error("Couldn't save \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Reads a saved file. One that's there but can't be read is set aside rather than left for the
    /// next save to replace with an empty one. Not for lists that are only remembered to save time.
    static func load<T: Decodable>(_ type: T.Type, from url: URL, decoder: JSONDecoder = HabitStore.decoder, now: Date = Date()) -> T? {
        if let data = try? Data(contentsOf: url), let value = try? decoder.decode(type, from: data) { return value }
        if FileManager.default.fileExists(atPath: url.path) { setAside(url, now: now) }
        return nil
    }

    /// Lines of a log that couldn't be read, kept in a file of their own beside it. False when they
    /// couldn't be, and so are still only in the log.
    static func keepDamaged(_ lines: [Data], of url: URL, now: Date = Date()) -> Bool {
        let aside = url.deletingPathExtension().appendingPathExtension("damaged-\(Int(now.timeIntervalSince1970)).\(url.pathExtension)")
        guard append(Data(lines.joined(separator: [0x0A])), to: aside) else { return false }
        log.error("\(lines.count) lines of \(url.lastPathComponent, privacy: .public) couldn't be read; kept in \(aside.lastPathComponent, privacy: .public)")
        return true
    }

    /// Moves a file RamClean can't read out of the way instead of overwriting it, so what was in
    /// it can still be recovered. Returns where it went.
    @discardableResult
    static func setAside(_ url: URL, now: Date = Date()) -> URL? {
        let stamp = Int(now.timeIntervalSince1970)
        let aside = url.deletingPathExtension().appendingPathExtension("damaged-\(stamp).\(url.pathExtension)")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            log.error("\(url.lastPathComponent, privacy: .public) couldn't be read; kept as \(aside.lastPathComponent, privacy: .public)")
            return aside
        } catch {
            log.error("Couldn't set aside \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func fail(_ verb: String, _ url: URL) -> Bool {
        let why = String(cString: strerror(errno))
        log.error("Couldn't \(verb, privacy: .public) \(url.lastPathComponent, privacy: .public): \(why, privacy: .public)")
        return false
    }
}
