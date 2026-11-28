import SwiftUI
import UIKit

extension PhotoEditAdjustment {
    var label: LocalizedStringResource {
        switch self {
        case .exposure: "Exposure"
        case .temperature: "Color temperature"
        case .tint: "Tint"
        }
    }

    var colors: [UIColor] {
        switch self {
        case .temperature: [.systemBlue, .systemGray4, .systemOrange]
        case .tint: [.systemGreen, .systemGray4, .systemPurple]
        case .exposure: [.label, .label]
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
        case .exposure: Color(uiColor: PhotoAdjustmentSlider.Track.accent)
        case .temperature: value < 0 ? .blue : .orange
        case .tint: value < 0 ? .green : .purple
        }
    }

}

/// UIKit owns the drag, deceleration, edge bounce, and interruption. The index stays fixed
/// while the tick marks travel with the scroll view's content.
struct PhotoAdjustmentSlider: UIViewRepresentable {
    let kind: PhotoEditAdjustment
    @Binding var position: Double
    let bypassed: Bool
    let onDrag: (Double?) -> Void
    @Environment(\.isEnabled) private var isEnabled

    func makeUIView(context: Context) -> Track { Track(kind: kind) }

    func updateUIView(_ slider: Track, context: Context) {
        slider.onDetent = { position = $0 }
        slider.onDrag = onDrag
        slider.configure(kind: kind, position: position, bypassed: bypassed)
        slider.accessibilityLabel = String(localized: kind.label)
        slider.accessibilityValue = bypassed ? String(localized: "Off") : Int(position.rounded()).formatted()
        let opacity: CGFloat = bypassed ? 0.4 : 1
        if slider.alpha != opacity {
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18, delay: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) { slider.alpha = opacity }
        }
        slider.isEnabled = isEnabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Track, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: 44)
    }

    final class Track: UISlider, UIScrollViewDelegate {
        private var kind: PhotoEditAdjustment
        var onDetent: ((Double) -> Void)?
        var onDrag: ((Double?) -> Void)?
        private let scroll = UIScrollView()
        private let scale = UIView()
        private let edges = CAGradientLayer()
        private let marks = CAGradientLayer()
        private let ticks = CAShapeLayer()
        private let index = CALayer()
        private let zero = CALayer()
        private let feedback = UISelectionFeedbackGenerator()
        private var moving = false
        private var bypassed = false
        private var lastRaw: Double?
        private var position = 0.0
        private var layoutSize = CGSize.zero
        private var lastFeedback = -Double.infinity
        // Match Photos' held drag after the pan recognizer consumes its initial touch slop.
        private let pointsPerLevel: CGFloat = 1.85
        private var reversed: Bool { effectiveUserInterfaceLayoutDirection == .rightToLeft }
        static let accent = UIColor { $0.userInterfaceStyle == .dark ? .systemYellow : UIColor(red: 0.66, green: 0.45, blue: 0.02, alpha: 1) }

        init(kind: PhotoEditAdjustment) {
            self.kind = kind
            super.init(frame: .zero)
            minimumValue = -100
            maximumValue = 100
            minimumTrackTintColor = .clear
            maximumTrackTintColor = .clear
            let clear = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
            setThumbImage(clear, for: .normal)
            setThumbImage(clear, for: .highlighted)
            isAccessibilityElement = true
            scroll.accessibilityElementsHidden = true
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.semanticContentAttribute = .forceLeftToRight
            scroll.decelerationRate = UIScrollView.DecelerationRate(rawValue: 0.991)
            scroll.showsHorizontalScrollIndicator = false
            scroll.showsVerticalScrollIndicator = false
            scroll.scrollsToTop = false
            scroll.delegate = self
            addSubview(scroll)
            scroll.addSubview(scale)
            scale.isUserInteractionEnabled = false
            marks.startPoint = CGPoint(x: 0, y: 0.5)
            marks.endPoint = CGPoint(x: 1, y: 0.5)
            marks.mask = ticks
            scale.layer.addSublayer(marks)
            scale.layer.addSublayer(zero)
            layer.addSublayer(index)
            edges.startPoint = CGPoint(x: 0, y: 0.5)
            edges.endPoint = CGPoint(x: 1, y: 0.5)
            edges.colors = [UIColor.clear.cgColor, UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
            edges.locations = [0, 0.08, 0.92, 1]
            layer.mask = edges
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitLayoutDirection.self]) { (slider: Track, _) in
                slider.layoutSize = .zero
                slider.setNeedsLayout()
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isEnabled: Bool {
            didSet {
                guard oldValue != isEnabled else { return }
                if !isEnabled { moving = false }
                scroll.isScrollEnabled = isEnabled
            }
        }

        func configure(kind: PhotoEditAdjustment, position newPosition: Double, bypassed: Bool = false) {
            let switchedOff = bypassed && !self.bypassed
            self.bypassed = bypassed
            let changed = self.kind != kind
            if changed {
                self.kind = kind
                layoutSize = .zero
                setNeedsLayout()
                if window != nil && !UIAccessibility.isReduceMotionEnabled {
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.16
                    marks.add(fade, forKey: "changeScale")
                }
            }
            guard changed || switchedOff || abs(position - newPosition) > 0.000001 else { return }
            moving = false
            lastRaw = nil
            if scroll.isDragging || scroll.isDecelerating {
                scroll.isScrollEnabled = false
                scroll.isScrollEnabled = isEnabled
            }
            position = newPosition
            value = Float(newPosition)
            alignIndex()
        }

        private func offset(for level: Double) -> CGFloat {
            (100 + (reversed ? -level : level)) * pointsPerLevel
        }

        private func level(at offset: CGFloat) -> Double {
            let level = min(100, max(-100, offset / pointsPerLevel - 100))
            return reversed ? -level : level
        }

        private func alignIndex() {
            scroll.setContentOffset(CGPoint(x: offset(for: position), y: 0), animated: false)
            updateIndex()
        }

        private func updateIndex() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let neutral = position.rounded() == 0
            zero.isHidden = neutral
            marks.opacity = kind == .exposure ? (neutral ? 0.22 : 0.62) : 1
            index.backgroundColor = (neutral ? UIColor.secondaryLabel : Self.accent).resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            moving = true
            lastRaw = nil
            lastFeedback = -.infinity
            feedback.prepare()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard moving else { return }
            let raw = level(at: scrollView.contentOffset.x)
            guard raw != lastRaw else { return }
            lastRaw = raw
            onDrag?(raw)
            let next = raw.rounded()
            guard next != position.rounded() else { return }
            let crossedMark = Int(next / 5) != Int(position / 5) || next == 0
            select(next)
            let now = CACurrentMediaTime()
            if crossedMark && scrollView.isDragging && now - lastFeedback >= 0.035 {
                feedback.selectionChanged()
                feedback.prepare()
                lastFeedback = now
            }
        }

        func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                       targetContentOffset target: UnsafeMutablePointer<CGPoint>) {
            let projected = UIAccessibility.isReduceMotionEnabled ? scrollView.contentOffset.x : target.pointee.x
            target.pointee.x = offset(for: level(at: projected).rounded())
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishScrolling() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScrolling() }

        private func finishScrolling() {
            guard moving else { return }
            moving = false
            if lastRaw != nil {
                let next = level(at: scroll.contentOffset.x).rounded()
                if next != position { select(next) }
            }
            alignIndex()
            lastRaw = nil
            onDrag?(nil)
        }

        override func accessibilityIncrement() { advance(by: 1) }
        override func accessibilityDecrement() { advance(by: -1) }

        private func advance(by direction: Double) {
            let next = direction > 0 ? floor(position + 0.000001) + 1 : ceil(position - 0.000001) - 1
            let bounded = min(100, max(-100, next))
            guard bounded != position else { return }
            moving = false
            select(bounded)
            alignIndex()
            onDrag?(nil)
        }

        private func select(_ level: Double) {
            position = level
            value = Float(level)
            updateIndex()
            onDetent?(level)
            sendActions(for: .valueChanged)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, layoutSize != bounds.size else { return }
            layoutSize = bounds.size
            let length = 200 * pointsPerLevel
            scroll.frame = bounds
            scale.frame = CGRect(x: 0, y: 0, width: bounds.width + length, height: bounds.height)
            scroll.contentSize = scale.bounds.size
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            edges.frame = bounds
            let baseline = bounds.midY + 9
            marks.frame = CGRect(x: bounds.midX - 1, y: baseline - 14, width: length + 2, height: 14)
            ticks.frame = marks.bounds
            let path = CGMutablePath()
            for level in stride(from: -100, through: 100, by: 5) {
                let height: CGFloat = level.isMultiple(of: 25) ? 14 : 10
                path.addRect(CGRect(x: 0.25 + CGFloat(level + 100) * pointsPerLevel, y: 14 - height, width: 1.5, height: height))
            }
            ticks.path = path
            let palette = reversed ? Array(kind.colors.reversed()) : kind.colors
            marks.colors = palette.map { $0.resolvedColor(with: traitCollection).cgColor }
            zero.backgroundColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
            zero.cornerRadius = 2
            zero.frame = CGRect(x: bounds.midX + length / 2 - 2, y: baseline - 20, width: 4, height: 4)
            index.frame = CGRect(x: bounds.midX - 1, y: baseline - 24, width: 2, height: 24)
            CATransaction.commit()
            if !moving { alignIndex() }
        }
    }
}
