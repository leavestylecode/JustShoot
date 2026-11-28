import SwiftUI
import UIKit

/// A native adjustable control with one engraved tick per editable step.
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
            case .temperature: [.systemBlue, .tertiaryLabel, .systemOrange]
            case .tint: [.systemPurple, .tertiaryLabel, .systemGreen]
            case .exposure: [.secondaryLabel, .secondaryLabel]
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

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Track, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: 44)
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
        private let ticks = CAShapeLayer()
        private let zero = CALayer()
        private var cachedScale = CGRect.null

        init(kind: Kind) {
            self.kind = kind
            range = -kind.limit...kind.limit
            super.init(frame: .zero)
            minimumTrackTintColor = .clear
            maximumTrackTintColor = .clear
            gradient.startPoint = CGPoint(x: 0, y: 0.5)
            gradient.endPoint = CGPoint(x: 1, y: 0.5)
            gradient.mask = ticks
            layer.insertSublayer(gradient, at: 0)
            layer.insertSublayer(zero, above: gradient)
            updateAppearance()
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self,
                                     UITraitLayoutDirection.self, UITraitDisplayScale.self]) { (slider: Track, _) in
                slider.updateAppearance()
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        func configure(range: ClosedRange<Double>, value: Double) {
            if self.range != range || minimumValue != Float(range.lowerBound) || maximumValue != Float(range.upperBound) {
                self.range = range
                minimumValue = Float(range.lowerBound)
                maximumValue = Float(range.upperBound)
                cachedScale = .null
                setNeedsLayout()
            }
            detentValue = value
            if self.value != Float(value) { self.value = Float(value) }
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

        private func updateAppearance() {
            // Supply the same pointer while tracking to avoid the system thumb's change of shape.
            let format = UIGraphicsImageRendererFormat()
            format.scale = max(1, traitCollection.displayScale)
            let pointer = UIGraphicsImageRenderer(size: CGSize(width: 11, height: 24), format: format).image { _ in
                let stem = UIBezierPath(roundedRect: CGRect(x: 4, y: 2, width: 3, height: 20), cornerRadius: 1.5)
                UIColor.secondarySystemBackground.resolvedColor(with: traitCollection).setStroke()
                stem.lineWidth = 3
                stem.stroke()
                UIColor.label.resolvedColor(with: traitCollection).setFill()
                stem.fill()
            }.withRenderingMode(.alwaysOriginal)
            setThumbImage(pointer, for: .normal)
            setThumbImage(pointer, for: .highlighted)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let colors = kind.colors
            let ordered = effectiveUserInterfaceLayoutDirection == .rightToLeft ? Array(colors.reversed()) : colors
            gradient.colors = ordered.map { $0.resolvedColor(with: traitCollection).cgColor }
            zero.backgroundColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
            cachedScale = .null
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let track = trackRect(forBounds: bounds)
            let first = thumbRect(forBounds: bounds, trackRect: track, value: minimumValue).midX
            let last = thumbRect(forBounds: bounds, trackRect: track, value: maximumValue).midX
            let scale = CGRect(x: min(first, last), y: track.midY - 8, width: abs(last - first), height: 16)
            guard scale.width > 0, scale != cachedScale else { return }
            cachedScale = scale
            let count = max(1, Int(((range.upperBound - range.lowerBound) / kind.step).rounded()))
            let path = CGMutablePath()
            for index in 0...count {
                let height: CGFloat = index.isMultiple(of: 5) ? 14 : 7
                let x = scale.width * CGFloat(index) / CGFloat(count)
                path.addRoundedRect(in: CGRect(x: x - 0.75, y: (scale.height - height) / 2, width: 1.5, height: height),
                                    cornerWidth: 0.75, cornerHeight: 0.75)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Leave both end ticks fully inside the mask.
            gradient.frame = scale.insetBy(dx: -1, dy: 0)
            ticks.frame = CGRect(origin: CGPoint(x: 1, y: 0), size: scale.size)
            ticks.path = path
            zero.isHidden = !range.contains(0)
            let fraction = -range.lowerBound / (range.upperBound - range.lowerBound)
            zero.frame = CGRect(x: first + (last - first) * fraction - 1.5, y: scale.maxY + 2, width: 3, height: 3)
            zero.cornerRadius = 1.5
            CATransaction.commit()
        }
    }
}
