import Foundation

/// Tests the model on answers it hasn't seen, against the rules of thumb, so it only counts for
/// as much as it has earned.
public enum ModelCheck {
    public struct Result: Codable, Equatable, Sendable {
        /// Answers held back.
        public var tested: Int
        /// Share it got right, 0…1: the average of its share for quits and its share for keeps, so
        /// always guessing the commoner answer scores 0.5.
        public var model: Double
        public var rules: Double

        public init(tested: Int, model: Double, rules: Double) { self.tested = tested; self.model = model; self.rules = rules }
    }

    /// The most the model ever counts.
    public static let maxWeight = 0.85
    /// The most it counts before there are enough answers to test it.
    public static let untestedWeight = 0.5
    static let minPerClass = 3
    /// Beating the rules by this much earns full weight; trailing by this much earns none.
    static let fullLead = 0.1
    /// Being this far above guessing (0.5) is needed for full weight, however bad the rules are.
    static let fullSkill = 0.2

    /// Holds back the newest fifth of each kind of answer, since what matters is how it does on
    /// what you do next. Nil when that's under `minPerClass` of either.
    public static func split(_ rows: [TrainingExample]) -> (train: [TrainingExample], test: [TrainingExample])? {
        var train: [TrainingExample] = [], test: [TrainingExample] = []
        for label in [Label.deadweight, .keep] {
            let mine = rows.filter { $0.label == label }.sorted { $0.date < $1.date }
            let held = mine.count / 5
            guard held >= minPerClass else { return nil }
            train += mine.dropLast(held)
            test += mine.suffix(held)
        }
        return (train, test)
    }

    /// Learns from all but the newest answers and scores those, next to the rules of thumb.
    public static func check(_ rows: [TrainingExample]) -> Result? {
        guard let (train, test) = split(rows), let trial = UsageModel.fit(train) else { return nil }
        return Result(tested: test.count, model: accuracy(test, score: trial.probability), rules: accuracy(test, score: HeuristicScorer.score))
    }

    /// Average of the share of quits and of keeps that `score` puts on the right side of a half.
    public static func accuracy(_ rows: [TrainingExample], score: (FeatureVector) -> Double) -> Double {
        let shares = [Label.deadweight, .keep].compactMap { label -> Double? in
            let mine = rows.filter { $0.label == label }
            guard !mine.isEmpty else { return nil }
            return Double(mine.filter { (score($0.features) >= 0.5) == (label == .deadweight) }.count) / Double(mine.count)
        }
        return shares.isEmpty ? 0 : shares.reduce(0, +) / Double(shares.count)
    }

    /// The model's share of the score: grows with the number of answers, then scaled by how it did
    /// against the rules of thumb (level with them it gets half) and against guessing.
    public static func weight(answers: Int, check: Result?) -> Double {
        let ceiling = min(maxWeight, Double(answers) / 40)
        guard let check else { return min(ceiling, untestedWeight) }
        let lead = (check.model - check.rules) / fullLead
        let skill = (check.model - 0.5) / fullSkill
        return ceiling * min(1, max(0, 0.5 + lead / 2)) * min(1, max(0, skill))
    }
}
