import SwiftUI
import UIKit

/// Drag the scale under a fixed index. A single native accessibility slider owns the focused adjustment.
struct PhotoAdjustmentSlider: UIViewRepresentable {
    enum Kind: Int, CaseIterable {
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
            case .exposure: 0.1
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
            case .temperature: [.systemBlue, .systemGray4, .systemOrange]
            case .tint: [.systemPurple, .systemGray4, .systemGreen]
            case .exposure: [.tertiaryLabel, .secondaryLabel]
            }
        }

        var recipeKey: WritableKeyPath<PhotoEditRecipe, Double> {
            switch self {
            case .exposure: \.exposure
            case .temperature: \.temperatureOffset
            case .tint: \.tint
            }
        }

        var symbol: String {
            switch self {
            case .exposure: "plusminus.circle"
            case .temperature: "thermometer.medium"
            case .tint: "drop.halffull"
            }
        }

        @MainActor func indicatorColor(for value: Double) -> Color {
            switch self {
            case .exposure: Color(uiColor: Track.accent)
            case .temperature: value < 0 ? .blue : .orange
            case .tint: value < 0 ? .purple : .green
            }
        }

        func quantize(_ number: Double, in range: ClosedRange<Double>) -> Double {
            let ticksPerUnit = 1 / step
            let snapped = (number * ticksPerUnit).rounded() / ticksPerUnit
            return min(range.upperBound, max(range.lowerBound, snapped))
        }

        func reading(_ number: Double) -> String {
            let unit = self == .exposure ? " EV" : self == .temperature ? " K" : ""
            return dialReading(number) + unit
        }

        func dialReading(_ number: Double) -> String {
            number.formatted(.number.precision(.fractionLength(0...2)).sign(strategy: .always(includingZero: false)))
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

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Track, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        let height = proposal.height.flatMap { $0.isFinite ? $0 : nil } ?? 44
        return CGSize(width: width, height: max(44, height))
    }

    final class Track: UISlider {
        private let kind: Kind
        private var range: ClosedRange<Double>
        private var startX: CGFloat = 0
        private var startValue = 0.0
        private var dragValue: Double?
        private var settling = false
        fileprivate private(set) var detentValue = 0.0
        private let feedback = UISelectionFeedbackGenerator()
        private var lastFeedback = -Double.infinity
        static let accent = UIColor { $0.userInterfaceStyle == .dark ? .systemYellow : UIColor(red: 0.66, green: 0.45, blue: 0.02, alpha: 1) }
        private let marks = CAGradientLayer()
        private let ticks = CAShapeLayer()
        private let index = CALayer()
        private let zero = CALayer()
        private var scaleSize = CGSize.zero
        private var travel: CGFloat { max(1, bounds.width - 12) }
        private var reversed: Bool { effectiveUserInterfaceLayoutDirection == .rightToLeft }

        init(kind: Kind) {
            self.kind = kind
            range = -kind.limit...kind.limit
            super.init(frame: .zero)
            minimumValue = Float(range.lowerBound)
            maximumValue = Float(range.upperBound)
            value = 0
            minimumTrackTintColor = .clear
            maximumTrackTintColor = .clear
            let clear = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
            setThumbImage(clear, for: .normal)
            setThumbImage(clear, for: .highlighted)
            clipsToBounds = true
            marks.startPoint = CGPoint(x: 0, y: 0.5)
            marks.endPoint = CGPoint(x: 1, y: 0.5)
            marks.mask = ticks
            layer.addSublayer(marks)
            layer.addSublayer(zero)
            layer.addSublayer(index)
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self,
                                     UITraitLayoutDirection.self]) { (slider: Track, _) in
                slider.scaleSize = .zero
                slider.setNeedsLayout()
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        func configure(range: ClosedRange<Double>, value: Double) {
            let rangeChanged = self.range != range
            if rangeChanged {
                self.range = range
                minimumValue = Float(range.lowerBound)
                maximumValue = Float(range.upperBound)
                scaleSize = .zero
                setNeedsLayout()
            }
            // UISlider's normalized Float can differ from the exact recipe detent.
            if rangeChanged || detentValue != value {
                dragValue = nil
                detentValue = value
                self.value = Float(value)
                setNeedsLayout()
            }
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            startX = touch.location(in: window).x
            startValue = detentValue
            settling = false
            dragValue = startValue
            lastFeedback = -.infinity
            feedback.prepare()
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            let distance = (touch.location(in: window).x - startX) / travel
            // The scale follows the finger under a stationary index, just like a physical ruler.
            let delta = distance * (reversed ? 1 : -1) * (range.upperBound - range.lowerBound)
            dragValue = min(range.upperBound, max(range.lowerBound, startValue + delta))
            setNeedsLayout()
            if detentValue != startValue || abs(delta) >= kind.step / 2 {
                select(startValue + delta, haptic: true)
            }
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) { settleOnDetent() }
        override func cancelTracking(with event: UIEvent?) { settleOnDetent() }

        private func settleOnDetent() {
            settling = dragValue != nil && dragValue != detentValue && !UIAccessibility.isReduceMotionEnabled
            dragValue = nil
            setNeedsLayout()
        }

        override func accessibilityIncrement() { advance(by: kind.step) }
        override func accessibilityDecrement() { advance(by: -kind.step) }

        private func advance(by step: Double) {
            // Older exposure edits can sit halfway between two current detents.
            let nearest = kind.quantize(detentValue, in: range)
            let alreadyAhead = step > 0 ? nearest > detentValue : nearest < detentValue
            select(alreadyAhead ? nearest : nearest + step, haptic: false)
        }

        private func select(_ raw: Double, haptic: Bool) {
            let next = kind.quantize(raw, in: range)
            guard next != detentValue else { return }
            detentValue = next
            value = Float(next)
            setNeedsLayout()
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
            guard bounds.width > 12 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if scaleSize != bounds.size {
                scaleSize = bounds.size
                let stops = max(1, Int(((range.upperBound - range.lowerBound) / kind.step).rounded()))
                let subdivisions = max(1, Int((travel / CGFloat(stops) / 9).rounded()))
                let count = stops * subdivisions
                let path = CGMutablePath()
                for tick in 0...count {
                    let x = 1 + travel * CGFloat(tick) / CGFloat(count)
                    let height: CGFloat = tick.isMultiple(of: subdivisions) ? 12 : 8
                    path.addRect(CGRect(x: x - 0.75, y: 14 - height, width: 1.5, height: height))
                }
                marks.bounds = CGRect(x: 0, y: 0, width: travel + 2, height: 14)
                ticks.frame = marks.bounds
                ticks.path = path
                let palette = reversed ? Array(kind.colors.reversed()) : kind.colors
                marks.colors = palette.map { $0.resolvedColor(with: traitCollection).cgColor }
                zero.backgroundColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
                zero.cornerRadius = 2
            }
            let span = range.upperBound - range.lowerBound
            let visibleValue = dragValue ?? detentValue
            let position = (visibleValue - range.lowerBound) / span
            let direction: CGFloat = reversed ? -1 : 1
            if settling {
                CATransaction.setDisableActions(false)
                CATransaction.setAnimationDuration(0.12)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
                settling = false
            }
            marks.position = CGPoint(x: bounds.midX + (0.5 - position) * travel * direction, y: bounds.midY + 3)
            let neutralX = bounds.midX - visibleValue / span * travel * direction
            zero.isHidden = !range.contains(0) || abs(neutralX - bounds.midX) < 2
            zero.frame = CGRect(x: neutralX - 2, y: bounds.midY - 12, width: 4, height: 4)
            CATransaction.setDisableActions(true)
            index.frame = CGRect(x: bounds.midX - 1, y: bounds.midY - 13, width: 2, height: 24)
            index.backgroundColor = (detentValue == 0 ? UIColor.label : Self.accent).resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
        }
    }
}
