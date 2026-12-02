import CoreGraphics
import UIKit

/// Keep gesture-driven LUT work within the camera's 30 fps cadence. New values can
/// replace the pending value without interrupting work or moving the next deadline.
struct CameraLUTPreparationCadence: Sendable {
    static let minimumInterval: TimeInterval = 1.0 / 30.0
    private var lastStartedAt: TimeInterval?

    func delay(at now: TimeInterval) -> TimeInterval {
        guard let lastStartedAt else { return 0 }
        return max(0, lastStartedAt + Self.minimumInterval - now)
    }

    mutating func started(at now: TimeInterval) { lastStartedAt = now }
}

/// Lock the intent for the rest of the gesture once its dominant axis is clear.
struct PreviewGestureRouting: Sendable {
    enum Intent: Sendable { case undecided, exposure, temperature }
    private static let dragThreshold: CGFloat = 14
    private static let tapSlop: CGFloat = 10
    private var exceededTapSlop = false
    private(set) var intent: Intent = .undecided

    static func axes(for translation: CGSize, orientation: UIDeviceOrientation) -> (vertical: CGFloat, horizontal: CGFloat) {
        switch orientation {
        case .portraitUpsideDown: return (translation.height, -translation.width)
        case .landscapeLeft: return (translation.width, translation.height)
        case .landscapeRight: return (-translation.width, -translation.height)
        default: return (-translation.height, translation.width)
        }
    }

    var shouldFocus: Bool { intent == .undecided && !exceededTapSlop }

    mutating func update(horizontal: CGFloat, vertical: CGFloat) -> Intent {
        guard intent == .undecided else { return intent }
        if !exceededTapSlop { exceededTapSlop = hypot(horizontal, vertical) >= Self.tapSlop }
        if abs(vertical) > Self.dragThreshold, abs(vertical) > abs(horizontal) * 1.5 {
            intent = .exposure
        } else if abs(horizontal) > Self.dragThreshold, abs(horizontal) > abs(vertical) * 1.5 {
            intent = .temperature
        }
        return intent
    }
}

/// Coalesces the frequent KVO callbacks without adding per-frame main-actor tasks.
struct WhiteBalanceReadingGate: Sendable {
    static let samplingInterval: TimeInterval = 0.5
    private var pending = false
    private var lastStarted: TimeInterval?

    mutating func begin(at now: TimeInterval) -> Bool {
        guard !pending, lastStarted.map({ now - $0 >= Self.samplingInterval }) ?? true else { return false }
        pending = true
        lastStarted = now
        return true
    }

    mutating func finish() { pending = false }
}

/// Accumulate movement from the current bias and clamp the running value for immediate reversal.
@MainActor
final class TemperatureCompensationDrag {
    private static let pointsPerUnit: CGFloat = 40
    private var bias: Float
    private var lastTranslation: CGFloat = 0

    init(bias: Float) {
        self.bias = bias
    }

    func update(horizontal: CGFloat) -> Float {
        guard horizontal.isFinite else { return bias }
        let change = Float((horizontal - lastTranslation) / Self.pointsPerUnit)
        let range = CameraWhiteBalanceCompensation.range
        bias = min(range.upperBound, max(range.lowerBound, bias + change))
        lastTranslation = horizontal
        return bias
    }
}
