import Foundation

public enum Label: String, Codable, Sendable {
    case deadweight, keep
}

/// One answer you gave: the app's features at that moment, and whether you quit it or kept it.
public struct TrainingExample: Codable, Equatable, Sendable {
    public var date: Date
    public var features: FeatureVector
    public var label: Label
    /// "notification", "window", "menu bar", "regret" (reopened soon after RamClean quit it),
    /// `ManualQuit.source` or `ManualQuit.reopenedSource`.
    public var source: String

    public init(date: Date, features: FeatureVector, label: Label, source: String) {
        self.date = date; self.features = features; self.label = label; self.source = source
    }
}

public struct ModelStatus: Codable, Equatable, Sendable {
    public var isTrained = false
    public var examples = 0
    public var deadweightExamples = 0
    public var keepExamples = 0
    public var trainedAt: Date?
    public var message = "Waiting for your first answers"
    /// How much the model counts vs. the rule of thumb (0…0.85).
    public var modelWeight = 0.0
    /// How it did on answers it wasn't trained on; nil when there were too few to hold any back.
    public var check: ModelCheck.Result?

    public init() {}
}

/// Your answers and what's learned from them (`UsageModel`), on this Mac.
/// Until there are enough answers of both kinds it stays untrained and RamClean relies on
/// `HeuristicScorer`; afterwards the two are blended, by as much as the model has earned.
public final class DeadweightModel {
    public static let minExamples = 8
    public static let minPerClass = 3
    /// The newest answers are kept, up to this many; older ones say less about you now. Each
    /// launch reads and fingerprints them all.
    public static let maxExamples = 1000
    /// Trims once this many over, so the file isn't rewritten for every answer.
    static let trimSlack = 100
    /// Always keeps this many of the rarer answer, so a long run of quits can't push out every keep.
    static let keepPerClass = 100

    public private(set) var examples: [TrainingExample] = []
    public private(set) var status = ModelStatus()
    private var model: UsageModel?
    private let directory: URL
    private let fileURL: URL
    /// The last trained model and a fingerprint of the answers it was trained on.
    private let savedURL: URL
    private let lock = NSLock()
    /// True when the model came from disk at launch, so there's nothing to retrain yet.
    public private(set) var restoredFromDisk = false

    private struct SavedModel: Codable {
        var digest: UInt64
        var status: ModelStatus
        var model: UsageModel
    }

    public init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        fileURL = directory.appendingPathComponent("training.jsonl")
        savedURL = directory.appendingPathComponent("model.json")
        if let data = try? Data(contentsOf: fileURL) {
            var damaged: [Data] = []
            for line in data.split(separator: 0x0A) {
                if let e = try? HabitStore.decoder.decode(TrainingExample.self, from: Data(line)) { examples.append(e) } else { damaged.append(Data(line)) }
            }
            // Out of the way, so trimming the file later doesn't erase them. Only once they're safe elsewhere.
            if !damaged.isEmpty, SafeFile.keepDamaged(damaged, of: fileURL) { persist() }
        }
        refreshCounts()
        // Compiled Core ML model of earlier versions.
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("model.mlmodelc", isDirectory: true))
        restoredFromDisk = reload()
    }

    /// Loads the saved model if it was trained on exactly the answers there are now. False when
    /// there's none, or answers came in since (the current model stays until the next training).
    @discardableResult
    public func reload() -> Bool {
        let rows = snapshot()
        guard let data = try? Data(contentsOf: savedURL),
              let saved = try? HabitStore.decoder.decode(SavedModel.self, from: data),
              saved.digest == Self.digest(rows) else { return false }
        setStatus(saved.status, model: saved.model)
        return true
    }

    /// The answers as they are now, safe to read from any thread.
    public func snapshot() -> [TrainingExample] {
        lock.lock(); defer { lock.unlock() }
        return examples
    }

    /// A fingerprint of the answers (FNV-1a over their sorted-key JSON), stable across launches.
    static func digest(_ rows: [TrainingExample]) -> UInt64 {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for row in rows {
            for byte in (try? encoder.encode(row)) ?? Data() { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
            h = (h ^ 0x0A) &* 0x0000_0100_0000_01B3
        }
        return h
    }

    /// Appends one line to training.jsonl rather than rewriting the whole file.
    public func add(_ example: TrainingExample) {
        lock.lock(); defer { lock.unlock() }
        examples.append(example)
        if examples.count > Self.maxExamples + Self.trimSlack {
            examples = Self.trimmed(examples)
            persist()
        } else if let line = try? HabitStore.encoder.encode(example) {
            SafeFile.append(line, to: fileURL)
        }
        refreshCounts()
    }

    static func trimmed(_ rows: [TrainingExample]) -> [TrainingExample] {
        let newest = rows.count - maxExamples
        var perClass: [Label: Int] = [:]
        var keep = [Bool](repeating: false, count: rows.count)
        for i in rows.indices.reversed() {
            perClass[rows[i].label, default: 0] += 1
            keep[i] = i >= newest || perClass[rows[i].label]! <= keepPerClass
        }
        return zip(rows, keep).filter(\.1).map(\.0)
    }

    /// The quit you answered never happened (you cancelled the app's save dialog, say), so
    /// the "deadweight" answer recorded when you asked is taken back.
    @discardableResult
    public func removeLatest(key: String, since: Date, label: Label) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let i = examples.lastIndex(where: { $0.features.bundleID == key && $0.date >= since && $0.label == label }) else { return false }
        examples.remove(at: i)
        persist()
        refreshCounts()
        return true
    }

    /// You reopened an app RamClean quit: that answer was wrong, so flip it to "keep".
    @discardableResult
    public func relabelLatest(key: String, since: Date, to label: Label, source: String = "regret") -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let i = examples.lastIndex(where: { $0.features.bundleID == key && $0.date >= since }) else { return false }
        examples[i].label = label
        examples[i].source = source
        persist()
        refreshCounts()
        return true
    }

    /// Drops old answers that were only restarts (`RestartCleanup`). Returns how many went.
    @discardableResult
    public func removeRestarts(events: [HabitEvent]) -> Int {
        clean(copy: "training-before-restart-cleanup.jsonl") { RestartCleanup.clean($0, events: events) }
    }

    /// Drops answers picked up from apps being built rather than used (`TestBuild`).
    @discardableResult
    public func removeTestBuilds(launches: (_ key: String, _ on: Date) -> Int) -> Int {
        clean(copy: "training-before-test-build-cleanup.jsonl") { TestBuild.clean($0, launches: launches) }
    }

    /// Replaces the answers, keeping a copy of the file as it was.
    private func clean(copy name: String, _ body: ([TrainingExample]) -> [TrainingExample]) -> Int {
        lock.lock(); defer { lock.unlock() }
        let cleaned = body(examples)
        let dropped = examples.count - cleaned.count
        guard cleaned != examples else { return 0 }
        let copy = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: copy.path) { try? FileManager.default.copyItem(at: fileURL, to: copy) }
        examples = cleaned
        persist()
        refreshCounts()
        return dropped
    }

    /// How many answers came from `source` ("manual quit", "notification", …).
    public func count(source: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return examples.filter { $0.source == source }.count
    }

    /// Drops every answer about one app, so the next training relearns it from scratch.
    /// Returns how many were dropped.
    @discardableResult
    public func forget(key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let before = examples.count
        examples.removeAll { $0.features.bundleID == key }
        let dropped = before - examples.count
        if dropped > 0 { persist(); refreshCounts() }
        return dropped
    }

    public func reset() {
        lock.lock(); defer { lock.unlock() }
        examples = []; model = nil
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: savedURL)
        status = ModelStatus()
    }

    /// The status to use when there aren't enough answers to train on yet (and sets it), or nil
    /// when there are.
    public func notEnoughAnswers(_ rows: [TrainingExample]) -> ModelStatus? {
        var s = ModelStatus()
        s.examples = rows.count
        s.deadweightExamples = rows.filter { $0.label == .deadweight }.count
        s.keepExamples = rows.count - s.deadweightExamples
        guard rows.count < Self.minExamples || s.deadweightExamples < Self.minPerClass || s.keepExamples < Self.minPerClass else { return nil }
        s.message = "Needs \(Self.minExamples)+ answers with at least \(Self.minPerClass) quits and \(Self.minPerClass) keeps — using rules of thumb"
        setStatus(s, model: nil)
        return s
    }

    /// Learns from the answers as they are now, tests it on the newest ones, and saves it. Takes
    /// milliseconds. With too few answers it only says so.
    @discardableResult
    public func train(now: Date = Date()) -> ModelStatus {
        let rows = snapshot()
        if let s = notEnoughAnswers(rows) { return s }
        guard let m = UsageModel.fit(rows) else { return status }
        var s = ModelStatus()
        s.examples = rows.count
        s.deadweightExamples = rows.filter { $0.label == .deadweight }.count
        s.keepExamples = rows.count - s.deadweightExamples
        s.isTrained = true
        s.trainedAt = now
        s.check = ModelCheck.check(rows)
        s.modelWeight = ModelCheck.weight(answers: rows.count, check: s.check)
        s.message = "Trained on \(rows.count) answers"
        setStatus(s, model: m)
        if let data = try? HabitStore.encoder.encode(SavedModel(digest: Self.digest(rows), status: s, model: m)) {
            SafeFile.replace(savedURL, with: data)
        }
        return s
    }

    /// The model's probability that this app is deadweight, or nil when untrained.
    public func probability(_ f: FeatureVector) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return model?.probability(f)
    }

    /// Final score: rule of thumb, blended with the model once it is trained.
    public func score(_ f: FeatureVector) -> (value: Double, usedModel: Bool) {
        let h = HeuristicScorer.score(f)
        guard let p = probability(f) else { return (h, false) }
        let w = status.modelWeight
        return (w * p + (1 - w) * h, true)
    }

    // MARK: - Private

    private func setStatus(_ s: ModelStatus, model m: UsageModel?) {
        lock.lock(); defer { lock.unlock() }
        status = s; model = m
    }

    private func refreshCounts() {
        status.examples = examples.count
        status.deadweightExamples = examples.filter { $0.label == .deadweight }.count
        status.keepExamples = examples.count - status.deadweightExamples
    }

    private func persist() {
        var data = Data()
        for e in examples {
            if let line = try? HabitStore.encoder.encode(e) { data.append(line); data.append(0x0A) }
        }
        SafeFile.replace(fileURL, with: data)
    }
}
