import Foundation

enum CameraFillLightPolicy {
    static let preferenceKey = "photoCapture.lidarFillEnabled"
    static let initialSettle: TimeInterval = 0.42
    static let reductionSettle: TimeInterval = 0.24
    static let maximumHold: TimeInterval = 2
    static let depthFreshness: TimeInterval = 0.35

    static func distance(from samples: [Float], expectedCount: Int) -> Float? {
        guard expectedCount > 0 else { return nil }
        let ordered = samples.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !ordered.isEmpty, Double(ordered.count) / Double(expectedCount) >= 0.75 else { return nil }
        let median = ordered[ordered.count / 2]
        let spread = ordered[ordered.count * 9 / 10] - ordered[ordered.count / 10]
        guard (0.20...1.20).contains(median), spread <= max(0.05, median * 0.25) else { return nil }
        return median
    }

    static func level(distance: Float?) -> Float {
        guard let distance, (0.20...1.20).contains(distance) else { return 0.12 }
        let ratio = distance / 0.30
        return min(0.38, max(0.08, 0.20 * ratio * ratio))
    }

    static func reducedLevel(_ level: Float, highlightFraction: Double) -> Float {
        guard highlightFraction > 0.015 else { return level }
        return max(0.06, level * 0.65)
    }

    static func permits(flashEnabled: Bool, standardStill: Bool, deferred: Bool, zeroShutterLag: Bool) -> Bool {
        flashEnabled && standardStill && !deferred && !zeroShutterLag
    }
}
