import SwiftUI
import UIKit

/// Keep the system thumb, touch tracking and VoiceOver adjustments over a fine adjustment scale.
struct PhotoAdjustmentSlider: UIViewRepresentable {
    enum Kind {
        case exposure, temperature, tint

        var label: LocalizedStringResource {
            switch self {
            case .exposure: "Exposure compensation"
            case .temperature: "Color temperature"
            case .tint: "Tint"
            }
        }

        var limit: Double {
            switch self {
            case .exposure: 0.5
            case .temperature: 500
            case .tint: 10
            }
        }

        var step: Double {
            switch self {
            case .exposure: 0.05
            case .temperature: 25
            case .tint: 0.5
            }
        }

        func range(initial: Double) -> ClosedRange<Double> {
            // A legacy grade can sit outside the fine range. Keep its value and allow small moves toward neutral.
            if initial > limit { return max(0, initial - 2 * limit)...initial }
            if initial < -limit { return initial...min(0, initial + 2 * limit) }
            return -limit...limit
        }

        var colors: [UIColor] {
            switch self {
            case .temperature: [.systemBlue, .systemGray3, .systemOrange]
            case .tint: [.magenta, .systemGray3, .systemGreen]
            case .exposure: [.darkGray, .systemGray3, .lightGray]
            }
        }

        func quantize(_ number: Double, in range: ClosedRange<Double>) -> Double {
            let ticksPerUnit = 1 / step
            let snapped = (number * ticksPerUnit).rounded() / ticksPerUnit
            return min(range.upperBound, max(range.lowerBound, snapped))
        }

        func reading(_ number: Double) -> String {
            let unit = self == .exposure ? " EV" : self == .temperature ? " K" : ""
            return number.formatted(.number.precision(.fractionLength(0...2)).sign(strategy: .always(includingZero: false))) + unit
        }
    }

    let kind: Kind
    let initial: Double
    @Binding var value: Double
    @Environment(\.isEnabled) private var isEnabled

    func makeUIView(context: Context) -> Track {
        let slider = Track(kind: kind)
        slider.accessibilityLabel = String(localized: kind.label)
        slider.addAction(UIAction { [weak slider] _ in
            if let slider { value = slider.detentValue }
        }, for: .valueChanged)
        return slider
    }

    func updateUIView(_ slider: Track, context: Context) {
        slider.configure(range: kind.range(initial: initial), value: value)
        slider.accessibilityValue = kind.reading(value)
        slider.isEnabled = isEnabled
    }

    final class Track: UISlider {
        private let kind: Kind
        private var range: ClosedRange<Double>
        private var startX: CGFloat = 0
        private var startValue = 0.0
        fileprivate private(set) var detentValue = 0.0
        private let feedback = UISelectionFeedbackGenerator()
        private var lastFeedback = -Double.infinity
        private let gradient = CAGradientLayer()
        private let zero = CALayer()

        init(kind: Kind) {
            self.kind = kind
            range = -kind.limit...kind.limit
            super.init(frame: .zero)
            minimumTrackTintColor = .clear
            maximumTrackTintColor = .clear
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.cornerRadius = 2.5
            layer.insertSublayer(gradient, at: 0)
            gradient.addSublayer(zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        func configure(range: ClosedRange<Double>, value: Double) {
            self.range = range
            minimumValue = Float(range.lowerBound)
            maximumValue = Float(range.upperBound)
            detentValue = value
            self.value = Float(value)
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            startX = touch.location(in: self).x
            startValue = detentValue
            lastFeedback = -.infinity
            feedback.prepare()
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            let track = trackRect(forBounds: bounds)
            let thumb = thumbRect(forBounds: bounds, trackRect: track, value: value)
            let distance = (touch.location(in: self).x - startX) / max(1, track.width - thumb.width)
            let direction = effectiveUserInterfaceLayoutDirection == .rightToLeft ? -1.0 : 1.0
            select(startValue + distance * direction * (range.upperBound - range.lowerBound), haptic: true)
            return true
        }

        override func accessibilityIncrement() { select(detentValue + kind.step, haptic: false) }
        override func accessibilityDecrement() { select(detentValue - kind.step, haptic: false) }

        private func select(_ raw: Double, haptic: Bool) {
            let next = kind.quantize(raw, in: range)
            guard next != detentValue else { return }
            detentValue = next
            value = Float(next)
            sendActions(for: .valueChanged)
            let now = CACurrentMediaTime()
            if haptic, now - lastFeedback >= 0.035 {
                feedback.selectionChanged()
                feedback.prepare()
                lastFeedback = now
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let track = trackRect(forBounds: bounds)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.frame = CGRect(x: track.minX, y: track.midY - 2.5, width: track.width, height: 5)
            let colors = kind.colors
            let ordered = effectiveUserInterfaceLayoutDirection == .rightToLeft ? Array(colors.reversed()) : colors
            gradient.colors = ordered.map { $0.resolvedColor(with: traitCollection).cgColor }
            zero.isHidden = !range.contains(0)
            let fraction = -range.lowerBound / (range.upperBound - range.lowerBound)
            let center = effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 - fraction : fraction
            zero.frame = CGRect(x: gradient.bounds.width * center - 0.5, y: 0, width: 1, height: 5)
            zero.backgroundColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
        }
    }
}
