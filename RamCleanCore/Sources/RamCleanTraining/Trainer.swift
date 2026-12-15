import CoreML
import CreateML
import Foundation
import RamCleanCore

/// Trains the deadweight model with Create ML and saves it where `DeadweightModel.reload` finds
/// it. Runs in the RamClean Trainer helper (and in tests), never inside RamClean: Create ML keeps
/// ~10 MB and a pool of worker threads (one waking every 100 ms) for the life of the process
/// that used it.
public enum Trainer {
    /// Trains on the model's current answers, saves the result and loads it into `model`.
    @discardableResult
    public static func train(_ model: DeadweightModel) -> ModelStatus {
        let rows = model.snapshot()
        if let s = model.notEnoughAnswers(rows) { return s }
        do {
            let classifier = try fit(rows)
            let description = classifier.model.modelDescription
            guard let output = description.predictedProbabilitiesName
                ?? description.outputDescriptionsByName.first(where: { $0.value.type == .dictionary })?.key else {
                return model.failed("Training failed: the model has no probability output")
            }
            var s = ModelStatus()
            s.examples = rows.count
            s.deadweightExamples = rows.filter { $0.label == .deadweight }.count
            s.keepExamples = rows.count - s.deadweightExamples
            s.isTrained = true
            s.trainedAt = Date()
            s.modelWeight = min(0.85, Double(rows.count) / 40)
            s.message = "Trained on \(rows.count) answers"
            let fm = FileManager.default
            let source = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mlmodel")
            defer { try? fm.removeItem(at: source) }
            try classifier.write(to: source)
            let compiled = try MLModel.compileModel(at: source)
            guard model.saveTrained(compiled: compiled, rows: rows, status: s, output: output), model.reload() else {
                return model.failed("Training failed: couldn't save the model")
            }
            return model.status
        } catch {
            return model.failed("Training failed: \(error.localizedDescription)")
        }
    }

    static func fit(_ rows: [TrainingExample]) throws -> MLBoostedTreeClassifier {
        let rows = DeadweightModel.withGeneralized(rows)
        var cols: [String: MLDataValueConvertible] = [:]
        for key in FeatureVector.numericKeys { cols[key] = rows.map { $0.features.numericValues[key] ?? 0 } }
        cols["bundleID"] = rows.map(\.features.bundleID)
        cols["label"] = rows.map(\.label.rawValue)
        var params = MLBoostedTreeClassifier.ModelParameters()
        params.validation = .none
        params.maxDepth = 4
        params.maxIterations = 40
        params.minChildWeight = 0.1
        params.randomSeed = 42
        return try MLBoostedTreeClassifier(
            trainingData: try MLDataTable(dictionary: cols), targetColumn: "label",
            featureColumns: FeatureVector.numericKeys + ["bundleID"], parameters: params)
    }
}
