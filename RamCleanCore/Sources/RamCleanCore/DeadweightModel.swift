import CoreML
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

/// A Create ML boosted-tree classifier trained on your own answers, on this Mac.
/// Until there are enough answers of both kinds it stays untrained and RamClean
/// relies on `HeuristicScorer`; afterwards the two are blended, leaning on the
/// model more as answers accumulate.
///
/// This type keeps the answers, scores with Core ML and loads the saved model. Training itself
/// (Create ML) lives in `RamCleanTraining` and runs in the RamClean Trainer helper, so Create ML's
/// memory and worker threads leave with that process instead of staying in RamClean.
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
    private var model: MLModel?
    private var probabilityOutput: String?
    private var knownIDs: Set<String> = []
    /// Stand-in for apps the model has never seen an answer about.
    static let otherApp = "_other"
    private let directory: URL
    private let fileURL: URL
    /// The last trained model, compiled, and what it was trained on, so a launch with no new
    /// answers loads it instead of spending a second or more retraining.
    private let compiledURL: URL
    private let savedInfoURL: URL
    private let lock = NSLock()
    /// True when the model came from disk at launch, so there's nothing to retrain yet.
    public private(set) var restoredFromDisk = false

    private struct SavedModel: Codable {
        var digest: UInt64
        var status: ModelStatus
        var output: String
        var known: [String]
    }

    public init(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        fileURL = directory.appendingPathComponent("training.jsonl")
        compiledURL = directory.appendingPathComponent("model.mlmodelc", isDirectory: true)
        savedInfoURL = directory.appendingPathComponent("model.json")
        if let data = try? Data(contentsOf: fileURL) {
            examples = data.split(separator: 0x0A).compactMap { try? HabitStore.decoder.decode(TrainingExample.self, from: Data($0)) }
        }
        refreshCounts()
        restoredFromDisk = reload()
    }

    /// Loads the saved model if it was trained on exactly the answers there are now. False when
    /// there's none, or answers came in since (the current model stays until the next training).
    @discardableResult
    public func reload() -> Bool {
        let rows = snapshot()
        guard let data = try? Data(contentsOf: savedInfoURL),
              let saved = try? HabitStore.decoder.decode(SavedModel.self, from: data),
              saved.digest == Self.digest(rows),
              let m = try? MLModel(contentsOf: compiledURL) else { return false }
        setStatus(saved.status, model: m, output: saved.output, known: Set(saved.known))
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

    /// Saves a freshly trained model (compiled, at `compiled`, which is moved) with what it was
    /// trained on, for `reload`. The trainer calls this; false if it couldn't be saved.
    @discardableResult
    public func saveTrained(compiled: URL, rows: [TrainingExample], status: ModelStatus, output: String) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: compiledURL)
        guard (try? fm.moveItem(at: compiled, to: compiledURL)) != nil else { return false }
        let info = SavedModel(digest: Self.digest(rows), status: status, output: output, known: Array(Set(rows.map(\.features.bundleID))))
        guard let data = try? HabitStore.encoder.encode(info), (try? data.write(to: savedInfoURL, options: .atomic)) != nil else { return false }
        return true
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

    /// Drops old answers that were only restarts (`RestartCleanup`), keeping a copy of the file as it
    /// was. Returns how many went.
    @discardableResult
    public func removeRestarts(events: [HabitEvent]) -> Int {
        lock.lock(); defer { lock.unlock() }
        let cleaned = RestartCleanup.clean(examples, events: events)
        let dropped = examples.count - cleaned.count
        guard cleaned != examples else { return 0 }
        let copy = directory.appendingPathComponent("training-before-restart-cleanup.jsonl")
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
        examples = []; model = nil; probabilityOutput = nil; knownIDs = []
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: compiledURL)
        try? FileManager.default.removeItem(at: savedInfoURL)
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
        setStatus(s, model: nil, output: nil)
        return s
    }

    /// Marks training as failed, keeping the answer counts; scoring falls back to rules of thumb.
    @discardableResult
    public func failed(_ message: String) -> ModelStatus {
        var s = ModelStatus()
        s.message = message
        setStatus(s, model: nil, output: nil)
        lock.lock(); defer { lock.unlock() }
        refreshCounts()
        return status
    }

    private let training = NSLock()

    /// Trains in the RamClean Trainer helper (`helper`, the executable) and loads what it saved,
    /// so Create ML never runs inside RamClean. Waits for it; call off the main thread. With too
    /// few answers it doesn't start the helper at all.
    @discardableResult
    public func train(helper: URL?, timeout: TimeInterval = 300) -> ModelStatus {
        training.lock(); defer { training.unlock() }
        if let s = notEnoughAnswers(snapshot()) { return s }
        guard let helper else { return failed("RamClean Trainer is missing from the app, so it can't learn yet — using rules of thumb") }
        let task = Process()
        task.executableURL = helper
        task.arguments = [directory.path]
        task.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        task.standardError = errors
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do { try task.run() } catch { return failed("Couldn't start RamClean Trainer: \(error.localizedDescription)") }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            task.terminate()
            return failed("Training took over \(Int(timeout / 60)) minutes and was stopped — using rules of thumb")
        }
        if reload() { return status }
        if task.terminationStatus != 0 {
            let why = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return failed("Training failed: " + (why.isEmpty ? "RamClean Trainer exited with code \(task.terminationStatus)" : why))
        }
        // Answers came in while it trained: keep the current model; the next training picks them up.
        return status
    }

    /// The model's probability that this app is deadweight, or nil when untrained.
    public func probability(_ f: FeatureVector) -> Double? {
        lock.lock()
        let m = model, out = probabilityOutput, known = knownIDs
        lock.unlock()
        guard let m, let out else { return nil }
        return Self.probability(f, model: m, output: out, known: known)
    }

    /// What `model` says about `f`, for the loaded model above and one being checked by the trainer.
    public static func probability(_ f: FeatureVector, model m: MLModel, output out: String, known: Set<String>) -> Double? {
        var dict: [String: Any] = f.numericValues
        dict["bundleID"] = known.contains(f.bundleID) ? f.bundleID : otherApp
        guard let input = try? MLDictionaryFeatureProvider(dictionary: dict),
              let result = try? m.prediction(from: input),
              let probs = result.featureValue(for: out)?.dictionaryValue else { return nil }
        return probs[Label.deadweight.rawValue as NSString]?.doubleValue
            ?? probs.first { ($0.key as? String) == Label.deadweight.rawValue }?.value.doubleValue
    }

    /// Final score: rule of thumb, blended with the model once it is trained.
    public func score(_ f: FeatureVector) -> (value: Double, usedModel: Bool) {
        let h = HeuristicScorer.score(f)
        guard let p = probability(f) else { return (h, false) }
        let w = status.modelWeight
        return (w * p + (1 - w) * h, true)
    }

    // MARK: - Private

    /// Every answer is also trained on once as "_other", so the model learns a general pattern
    /// it can apply to apps you haven't answered about yet.
    public static func withGeneralized(_ rows: [TrainingExample]) -> [TrainingExample] {
        rows + rows.map { e in
            var copy = e
            copy.features.bundleID = otherApp
            return copy
        }
    }

    private func setStatus(_ s: ModelStatus, model m: MLModel?, output: String?, known: Set<String> = []) {
        lock.lock(); defer { lock.unlock() }
        status = s; model = m; probabilityOutput = output; knownIDs = known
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
