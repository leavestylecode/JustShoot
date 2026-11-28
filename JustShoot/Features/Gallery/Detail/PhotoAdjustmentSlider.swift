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

/// UIKit owns the drag, deceleration, edge bounce, and interruption.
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
        private let exposureRuler = ExposureRuler()
        private let index = CALayer()
        private let zero = CALayer()
        private let feedback = UISelectionFeedbackGenerator()
        private var moving = false
        private var hasTrackedExposure = false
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
            scale.layer.addSublayer(exposureRuler.layer)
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
            hasTrackedExposure = false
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

        private func updateIndex(at livePosition: Double? = nil) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if kind == .exposure {
                exposureRuler.select(at: livePosition ?? position,
                                     engaged: hasTrackedExposure || position != 0,
                                     animatePassage: moving && !UIAccessibility.isReduceMotionEnabled)
                zero.isHidden = exposureRuler.isAtZeroMark
            } else {
                let neutral = position.rounded() == 0
                zero.isHidden = neutral
                index.backgroundColor = (neutral ? UIColor.secondaryLabel : Self.accent).resolvedColor(with: traitCollection).cgColor
            }
            CATransaction.commit()
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            moving = true
            if kind == .exposure {
                hasTrackedExposure = true
                updateIndex(at: level(at: scrollView.contentOffset.x))
            }
            lastRaw = nil
            lastFeedback = -.infinity
            feedback.prepare()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard moving else { return }
            let raw = level(at: scrollView.contentOffset.x)
            guard raw != lastRaw else { return }
            lastRaw = raw
            if kind == .exposure { updateIndex(at: raw) }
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
            if kind != .exposure || !moving { updateIndex() }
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
            let exposure = kind == .exposure
            marks.isHidden = exposure
            index.isHidden = exposure
            exposureRuler.layer.isHidden = !exposure
            let baseline = bounds.midY + (exposure ? 12 : 9)
            if exposure {
                exposureRuler.layout(in: scale.bounds, startX: bounds.midX, baseline: baseline,
                                     spacing: pointsPerLevel * 5, reversed: reversed, traits: traitCollection)
            }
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
            let dot: CGFloat = exposure ? 6 : 4
            zero.cornerRadius = dot / 2
            zero.frame = CGRect(x: bounds.midX + length / 2 - dot / 2, y: baseline - (exposure ? 25 : 20), width: dot, height: dot)
            index.frame = CGRect(x: bounds.midX - 1, y: baseline - 24, width: 2, height: 24)
            CATransaction.commit()
            if moving { updateIndex(at: level(at: scroll.contentOffset.x)) }
            else { alignIndex() }
        }
    }
}

extension PhotoAdjustmentSlider {
    /// The active stroke belongs to the scrolling scale. As each stroke passes the
    /// reading point, Core Animation returns it to its resting height and contrast.
    @MainActor final class ExposureRuler {
        let layer = CALayer()
        private let strokes = (0...40).map { _ in CALayer() }
        private var selected: Int?
        private var engaged = false
        private var label = UIColor.label.cgColor
        private var accent = UIColor.systemYellow.cgColor
        private var lastCrossing: CFTimeInterval = 0

        var isAtZeroMark: Bool { selected == strokes.count / 2 }

        init() {
            for stroke in strokes {
                stroke.anchorPoint = CGPoint(x: 0.5, y: 1)
                stroke.bounds.size = CGSize(width: 2, height: 14)
                stroke.cornerRadius = 0.65
                layer.addSublayer(stroke)
            }
        }

        func layout(in bounds: CGRect, startX: CGFloat, baseline: CGFloat, spacing: CGFloat,
                    reversed: Bool, traits: UITraitCollection) {
            layer.frame = bounds
            label = UIColor.label.resolvedColor(with: traits).cgColor
            accent = UIColor.systemYellow.resolvedColor(with: traits).cgColor
            selected = nil
            for (i, stroke) in strokes.enumerated() {
                let slot = reversed ? strokes.count - 1 - i : i
                stroke.position = CGPoint(x: startX + CGFloat(slot) * spacing, y: baseline)
                rest(i)
            }
        }

        func select(at level: Double, engaged: Bool, animatePassage: Bool) {
            let next = min(strokes.count - 1, max(0, Int(floor((level + 100) / 5))))
            guard next != selected || self.engaged != engaged else { return }
            let now = CACurrentMediaTime()
            if let previous = selected, previous != next {
                let step = next > previous ? 1 : -1
                let distance = Double(abs(next - previous))
                let interval = min(now - lastCrossing, 1.0 / 15)
                for i in stride(from: previous, to: next, by: step) {
                    rest(i)
                    if animatePassage {
                        // A fast frame can cross several strokes. The first one passed first.
                        let age = interval * Double(abs(next - i) - 1) / distance
                        release(i, at: now - age)
                    }
                }
            }
            let stroke = strokes[next]
            stroke.removeAnimation(forKey: "passage")
            stroke.transform = CATransform3DMakeScale(1, 2, 1)
            stroke.backgroundColor = engaged ? accent : label
            stroke.opacity = 1
            layer.opacity = engaged ? 1 : 0.35
            selected = next
            self.engaged = engaged
            lastCrossing = now
        }

        private func rest(_ i: Int) {
            let stroke = strokes[i]
            stroke.removeAnimation(forKey: "passage")
            stroke.transform = CATransform3DIdentity
            stroke.backgroundColor = label
            stroke.opacity = i.isMultiple(of: 10) ? 0.7 : 0.4
        }

        private func release(_ i: Int, at time: CFTimeInterval) {
            let stroke = strokes[i]
            let height = CABasicAnimation(keyPath: "transform.scale.y")
            height.fromValue = 2
            height.toValue = 1
            let contrast = CABasicAnimation(keyPath: "opacity")
            contrast.fromValue = 1
            contrast.toValue = stroke.opacity
            let passage = CAAnimationGroup()
            passage.beginTime = stroke.convertTime(time, from: nil)
            passage.duration = 0.23
            height.duration = passage.duration
            contrast.duration = passage.duration
            passage.animations = [height, contrast]
            passage.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.04, 0.40, 1)
            stroke.add(passage, forKey: "passage")
        }
    }
}
