import Foundation

/// The learned part of the score: where you draw the line on the rules of thumb.
///
/// A logistic regression with one input, `HeuristicScorer.score`. On one owner's 424 answers, always
/// trained on the past and tested on what came next, it got 70% right; the rules alone got 68%, and
/// both boosted trees and a regression over the raw usage numbers got 66% (2026-12-29). With only
/// dozens of "keep" answers there isn't more to learn than this without overfitting.
public struct UsageModel: Codable, Equatable, Sendable {
    var mean: Double
    var scale: Double
    var weight: Double
    var bias: Double

    /// Fits by plain gradient descent, with quits and keeps counting equally however many there are
    /// of each. Takes milliseconds. Nil unless there are answers of both kinds.
    public static func fit(_ rows: [TrainingExample]) -> UsageModel? {
        let quits = rows.filter { $0.label == .deadweight }.count, keeps = rows.count - quits
        guard quits > 0, keeps > 0 else { return nil }
        let raw = rows.map { HeuristicScorer.score($0.features) }, n = Double(rows.count)
        let mean = raw.reduce(0, +) / n
        let variance = raw.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n
        var m = UsageModel(mean: mean, scale: variance > 1e-9 ? variance.squareRoot() : 1, weight: 0, bias: 0)
        let xs = raw.map { ($0 - m.mean) / m.scale }
        for _ in 0..<300 {
            var dw = 0.0, db = 0.0
            for (x, row) in zip(xs, rows) {
                let quit = row.label == .deadweight
                let miss = ((quit ? 1 : 0) - m.sigmoid(x)) * 0.5 / Double(quit ? quits : keeps)
                dw += miss * x; db += miss
            }
            // The small pull back to zero keeps the weight sane when the rules separate the answers perfectly.
            // Never below zero: it moves the line on the rules, it doesn't turn them upside down.
            m.weight = max(0, m.weight + 0.5 * (dw - 0.01 * m.weight))
            m.bias += 0.5 * db
        }
        return m
    }

    /// 0 = keep, 1 = deadweight.
    public func probability(_ f: FeatureVector) -> Double { sigmoid((HeuristicScorer.score(f) - mean) / scale) }

    private func sigmoid(_ x: Double) -> Double { 1 / (1 + exp(-(weight * x + bias))) }
}
