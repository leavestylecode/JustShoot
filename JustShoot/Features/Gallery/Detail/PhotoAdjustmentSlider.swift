import SwiftUI
import UIKit

extension View {
    func photoEditorVerticalRuler() -> some View {
        frame(width: 230, height: 44)
            .rotationEffect(.degrees(-90))
            .frame(width: 44, height: 230)
    }
}

extension PhotoEditAdjustment {
    var label: LocalizedStringResource {
        switch self {
        case .exposure: "Exposure"
        case .temperature: "Color temperature"
        case .tint: "Tint"
        }
    }

    fileprivate var rulerColors: [UIColor] {
        switch self {
        case .temperature: [.systemBlue, .systemGray, .systemOrange]
        case .tint: [.systemGreen, .systemGray, .systemPurple]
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
    enum Kind: Equatable {
        case adjustment(PhotoEditAdjustment)
        case crop(PhotoCropAxis)

        var limit: Double {
            switch self {
            case .adjustment: 100
            case .crop(let axis): axis.limit
            }
        }

        var pointsPerUnit: CGFloat {
            switch self {
            case .adjustment: 1.85
            case .crop: 9
            }
        }

        var unitsPerMark: Int {
            switch self {
            case .adjustment: 5
            case .crop: 1
            }
        }

        func detent(at value: Double) -> Double {
            switch self {
            case .adjustment: value.rounded()
            case .crop: (value * 10).rounded() / 10
            }
        }

        func reading(at position: Double) -> String {
            let value = detent(at: position)
            if value == 0 { return 0.formatted() }
            return value.formatted(.number.precision(.fractionLength(0...1)))
        }

        var label: LocalizedStringResource {
            switch self {
            case .adjustment(let kind): kind.label
            case .crop(let axis): axis.label
            }
        }

        var colors: [UIColor] {
            switch self {
            case .adjustment(let kind): kind.rulerColors
            case .crop: [.label, .label]
            }
        }
    }

    let kind: Kind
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
        slider.accessibilityValue = bypassed ? String(localized: "Off") : kind.reading(at: position)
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
        private var kind: Kind
        var onDetent: ((Double) -> Void)?
        var onDrag: ((Double?) -> Void)?
        private let scroll = UIScrollView()
        private let scale = UIView()
        private let edges = CAGradientLayer()
        private let ruler = Ruler()
        private let zero = CALayer()
        private let feedback = UISelectionFeedbackGenerator()
        private var moving = false
        private var hasTracked = false
        private var bypassed = false
        private var lastRaw: Double?
        private var position = 0.0
        private var layoutSize = CGSize.zero
        private var lastFeedback = -Double.infinity
        private var reversed: Bool { effectiveUserInterfaceLayoutDirection == .rightToLeft }
        static let accent = UIColor { $0.userInterfaceStyle == .dark ? .systemYellow : UIColor(red: 0.66, green: 0.45, blue: 0.02, alpha: 1) }

        init(kind: Kind) {
            self.kind = kind
            super.init(frame: .zero)
            minimumValue = Float(-kind.limit)
            maximumValue = Float(kind.limit)
            minimumTrackTintColor = .clear
            maximumTrackTintColor = .clear
            let clear = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
            setThumbImage(clear, for: .normal)
            setThumbImage(clear, for: .highlighted)
            isAccessibilityElement = true
            accessibilityTraits.insert(.adjustable)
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
            scale.layer.addSublayer(ruler.layer)
            scale.layer.addSublayer(zero)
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

        func configure(kind: Kind, position newPosition: Double, bypassed: Bool = false) {
            let switchedOff = bypassed && !self.bypassed
            self.bypassed = bypassed
            let changed = self.kind != kind
            if changed {
                self.kind = kind
                minimumValue = Float(-kind.limit)
                maximumValue = Float(kind.limit)
                layoutSize = .zero
                setNeedsLayout()
                if window != nil && !UIAccessibility.isReduceMotionEnabled {
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.16
                    ruler.layer.add(fade, forKey: "changeScale")
                }
            }
            guard changed || switchedOff || abs(position - newPosition) > 0.000001 else { return }
            hasTracked = false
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
            (kind.limit + (reversed ? -level : level)) * kind.pointsPerUnit
        }

        private func level(at offset: CGFloat) -> Double {
            let level = min(kind.limit, max(-kind.limit, offset / kind.pointsPerUnit - kind.limit))
            return reversed ? -level : level
        }

        private func alignIndex() {
            scroll.setContentOffset(CGPoint(x: offset(for: position), y: 0), animated: false)
            updateIndex()
        }

        private func updateIndex(at livePosition: Double? = nil) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ruler.select(at: livePosition ?? position, engaged: hasTracked || position != 0,
                         animatePassage: moving && !UIAccessibility.isReduceMotionEnabled)
            zero.isHidden = ruler.isAtZeroMark
            CATransaction.commit()
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            moving = true
            hasTracked = true
            updateIndex(at: level(at: scrollView.contentOffset.x))
            lastRaw = nil
            lastFeedback = -.infinity
            feedback.prepare()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard moving else { return }
            let raw = level(at: scrollView.contentOffset.x)
            guard raw != lastRaw else { return }
            lastRaw = raw
            updateIndex(at: raw)
            onDrag?(raw)
            let next = kind.detent(at: raw)
            guard next != kind.detent(at: position) else { return }
            let spacing = Double(kind.unitsPerMark)
            let crossedMark = Int(next / spacing) != Int(position / spacing) || next == 0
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
            target.pointee.x = offset(for: kind.detent(at: level(at: projected)))
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishScrolling() }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { finishScrolling() }

        private func finishScrolling() {
            guard moving else { return }
            moving = false
            if lastRaw != nil {
                let next = kind.detent(at: level(at: scroll.contentOffset.x))
                if next != position { select(next) }
            }
            alignIndex()
            lastRaw = nil
            onDrag?(nil)
        }

        override func accessibilityIncrement() { advance(by: 1) }
        override func accessibilityDecrement() { advance(by: -1) }

        private func advance(by direction: Double) {
            let next: Double = switch kind {
            case .crop: position + direction
            case .adjustment: direction > 0 ? floor(position + 0.000001) + 1 : ceil(position - 0.000001) - 1
            }
            let bounded = min(kind.limit, max(-kind.limit, next))
            guard bounded != position else { return }
            moving = false
            select(bounded)
            alignIndex()
            onDrag?(nil)
        }

        private func select(_ level: Double) {
            position = level
            value = Float(level)
            if !moving { updateIndex() }
            onDetent?(level)
            sendActions(for: .valueChanged)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 0, layoutSize != bounds.size else { return }
            layoutSize = bounds.size
            let length = 2 * kind.limit * kind.pointsPerUnit
            scroll.frame = bounds
            scale.frame = CGRect(x: 0, y: 0, width: bounds.width + length, height: bounds.height)
            scroll.contentSize = scale.bounds.size
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            edges.frame = bounds
            let baseline = bounds.midY + 12
            ruler.layout(for: kind, in: scale.bounds, startX: bounds.midX, baseline: baseline,
                         spacing: kind.pointsPerUnit * CGFloat(kind.unitsPerMark), reversed: reversed, traits: traitCollection)
            zero.backgroundColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection).cgColor
            zero.cornerRadius = 3
            zero.frame = CGRect(x: bounds.midX + length / 2 - 3, y: baseline - 25, width: 6, height: 6)
            CATransaction.commit()
            if moving { updateIndex(at: level(at: scroll.contentOffset.x)) }
            else { alignIndex() }
        }
    }
}

extension PhotoAdjustmentSlider {
    /// The active stroke belongs to the scrolling scale. As each stroke passes the
    /// reading point, Core Animation returns it to its resting height and contrast.
    @MainActor final class Ruler {
        let layer = CALayer()
        private let ink = CAGradientLayer()
        private let strokeMask = CALayer()
        private let highlight = CALayer()
        private var strokes: [CALayer] = []
        private var unitsPerMark = 5
        private var majorMarkInterval = 10
        private var selected: Int?
        private var engaged = false
        private var idleOpacity: Float = 0.35
        private var label = UIColor.label.cgColor
        private var accent = UIColor.systemYellow.cgColor
        private var lastCrossing: CFTimeInterval = 0

        var isAtZeroMark: Bool { selected == strokes.count / 2 }

        init() {
            ink.mask = strokeMask
            layer.addSublayer(ink)
            highlight.bounds.size = CGSize(width: 2, height: 14)
            highlight.anchorPoint = CGPoint(x: 0.5, y: 1)
            highlight.cornerRadius = 0.65
            highlight.transform = CATransform3DMakeScale(1, 2, 1)
            layer.addSublayer(highlight)
        }

        private func resizeScale(to count: Int) {
            while strokes.count > count { strokes.removeLast().removeFromSuperlayer() }
            while strokes.count < count {
                let stroke = CALayer()
                stroke.anchorPoint = CGPoint(x: 0.5, y: 1)
                stroke.bounds.size = CGSize(width: 2, height: 14)
                stroke.cornerRadius = 0.65
                stroke.backgroundColor = UIColor.black.cgColor
                strokeMask.addSublayer(stroke)
                strokes.append(stroke)
            }
        }

        func layout(for kind: Kind, in bounds: CGRect, startX: CGFloat, baseline: CGFloat, spacing: CGFloat,
                    reversed: Bool, traits: UITraitCollection) {
            unitsPerMark = kind.unitsPerMark
            majorMarkInterval = switch kind {
            case .adjustment: 10
            case .crop: 5
            }
            resizeScale(to: 2 * Int(kind.limit) / unitsPerMark + 1)
            layer.frame = bounds
            ink.frame = layer.bounds
            strokeMask.frame = ink.bounds
            let first = startX / bounds.width
            let last = (startX + CGFloat(strokes.count - 1) * spacing) / bounds.width
            ink.startPoint = CGPoint(x: reversed ? last : first, y: 0.5)
            ink.endPoint = CGPoint(x: reversed ? first : last, y: 0.5)
            ink.colors = kind.colors.map { $0.resolvedColor(with: traits).cgColor }
            idleOpacity = kind == .adjustment(.temperature) || kind == .adjustment(.tint) ? 0.85 : 0.35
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
            guard !strokes.isEmpty else { return }
            let index = Double(strokes.count / 2) + level / Double(unitsPerMark)
            let next = min(strokes.count - 1, max(0, Int(floor(index))))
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
            stroke.opacity = 0
            highlight.position = stroke.position
            highlight.backgroundColor = engaged ? accent : label
            layer.opacity = engaged ? 1 : idleOpacity
            selected = next
            self.engaged = engaged
            lastCrossing = now
        }

        private func rest(_ i: Int) {
            let stroke = strokes[i]
            stroke.removeAnimation(forKey: "passage")
            stroke.opacity = (i - strokes.count / 2).isMultiple(of: majorMarkInterval) ? 0.7 : 0.4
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
