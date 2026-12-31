import CoreAudio
import Foundation

/// Which processes are playing sound right now (Core Audio's process objects, macOS 14+).
/// Used so that, say, Spotify is never suggested while music is playing.
public enum AudioActivity {
    public static func pidsPlayingAudio() -> Set<Int32> { read().playing }

    /// Every process Core Audio knows about, and which of them are playing.
    static func read() -> (ids: [AudioObjectID], playing: Set<Int32>) {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return ([], []) }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return ([], []) }

        var playing = Set<Int32>()
        for id in ids {
            var running: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(id, &runAddr, 0, nil, &runSize, &running) == noErr, running != 0 else { continue }

            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(id, &pidAddr, 0, nil, &pidSize, &pid) == noErr { playing.insert(pid) }
        }
        return (ids, playing)
    }
}

/// Which processes are playing, without asking Core Audio about each one on every check: that was
/// half of a check's time (2026-12-26), spent waiting on its server. Core Audio says when something
/// starts, stops, appears or goes; only then is the list read again, plus every five minutes
/// in case a notice was missed.
///
/// All of it happens on a queue of its own, and callers wait only so long. On an overloaded Mac the
/// audio server can take minutes to answer, and memory checks matter most just then.
public final class AudioMonitor: @unchecked Sendable {
    public static let resync: TimeInterval = 300
    private let notices = DispatchQueue(label: "com.amalmehta.RamClean.audio.notices", qos: .utility)
    private let reader = DispatchQueue(label: "com.amalmehta.RamClean.audio", qos: .utility)
    private let source: (() -> Set<Int32>)?

    private let lock = NSLock()
    // Guarded by `lock`.
    private var changed = true
    private var playing: Set<Int32> = []
    private var readAt = Date.distantPast
    private var listening = false
    private var pending: DispatchGroup?
    private var overdue = false
    private var readCount = 0
    // Used only on `reader`.
    private var watched: Set<AudioObjectID> = []

    /// `source` stands in for Core Audio in tests.
    public init(source: (() -> Set<Int32>)? = nil) { self.source = source }

    /// Full reads so far (for tests and benchmarks).
    public var reads: Int { lock.lock(); defer { lock.unlock() }; return readCount }

    /// What's playing, or what was at the last answer if Core Audio doesn't reply within `wait`.
    /// Once it's late, later calls don't wait at all until it has replied.
    public func pids(now: Date = Date(), wait: TimeInterval = 1) -> Set<Int32> {
        lock.lock()
        let age = now.timeIntervalSince(readAt)
        // Without the notices, read every time, as before. A read already under way (`warm`) is waited for.
        if pending == nil, listening, !changed, age >= 0, age < Self.resync { defer { lock.unlock() }; return playing }
        let group = startReading(now: now), late = overdue
        lock.unlock()
        let answered = group.wait(timeout: .now() + (late ? 0 : wait)) == .success
        lock.lock(); defer { lock.unlock() }
        if !answered, pending === group { overdue = true }
        return playing
    }

    /// Starts a read now if one is due, without waiting for it, so Core Audio answers while the
    /// caller does other work (reading processes) and `pids` finds the answer ready: its server
    /// takes 15-80 ms to reply, which was otherwise added to the check.
    public func warm(now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        let age = now.timeIntervalSince(readAt)
        if listening, !changed, age >= 0, age < Self.resync { return }
        _ = startReading(now: now)
    }

    /// Asks again, whatever the notices say. Nil if Core Audio doesn't answer in time, which means
    /// not knowing: don't treat it as silence.
    public func fresh(wait: TimeInterval = 5) -> Set<Int32>? {
        lock.lock()
        let group = startReading(now: Date())
        lock.unlock()
        guard group.wait(timeout: .now() + wait) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return playing
    }

    /// Joins the read under way, or starts one. Call with `lock` held.
    private func startReading(now: Date) -> DispatchGroup {
        if let pending { return pending }
        let group = DispatchGroup()
        pending = group
        changed = false // before reading: a change while reading means another read next time
        group.enter()
        reader.async { [self] in
            let found = source?() ?? readAndWatch()
            lock.lock()
            playing = found; readAt = now; readCount += 1
            pending = nil; overdue = false
            lock.unlock()
            group.leave()
        }
        return group
    }

    private func readAndWatch() -> Set<Int32> {
        lock.lock(); let isListening = listening; lock.unlock()
        if !isListening {
            let system = AudioObjectID(kAudioObjectSystemObject)
            let ok = watch(system, kAudioHardwarePropertyProcessObjectList)
            _ = watch(system, kAudioHardwarePropertyServiceRestarted)
            lock.lock(); listening = ok; lock.unlock()
        }
        let (ids, found) = AudioActivity.read()
        let new = Set(ids).subtracting(watched)
        for id in new {
            _ = watch(id, kAudioProcessPropertyIsRunningOutput)
            _ = watch(id, kAudioProcessPropertyIsRunning)
        }
        watched = Set(ids)
        // One may have started between being read and being watched.
        return new.isEmpty ? found : AudioActivity.read().playing
    }

    private func watch(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        return AudioObjectAddPropertyListenerBlock(id, &addr, notices) { [weak self] _, _ in
            guard let self else { return }
            self.lock.lock(); self.changed = true; self.lock.unlock()
        } == noErr
    }
}
