import SwiftUI
import UIKit

struct CameraEntryViewfinderCover: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isOpen: Bool
    let shutterAnimationEnabled: Bool

    var body: some View {
        Iris(isOpen: isOpen, animates: shutterAnimationEnabled && !reduceMotion)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Preparing camera")
            .accessibilityIdentifier("preparation_screen")
            .accessibilityHidden(isOpen)
            .allowsHitTesting(false)
    }

    private struct Iris: UIViewRepresentable {
        let isOpen: Bool
        let animates: Bool

        func makeUIView(context: Context) -> CameraEntryIrisView { CameraEntryIrisView() }

        func updateUIView(_ view: CameraEntryIrisView, context: Context) {
            view.update(isOpen: isOpen, animates: animates,
                style: context.environment.colorScheme == .dark ? .dark : .light)
        }
    }
}

/// Keep the cover opaque until the session confirms that the filtered frame was presented.
final class CameraEntryIrisView: UIView {
    static let openingDuration: TimeInterval = 0.30
    private let diaphragm = ApertureDiaphragm(motion: .entry)
    private var isOpen: Bool?
    private var openingStart: CFTimeInterval?
    private var style: UIUserInterfaceStyle = .unspecified

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        layer.addSublayer(diaphragm.layer)
    }

    required init?(coder: NSCoder) { nil }

    func update(isOpen: Bool, animates: Bool, style: UIUserInterfaceStyle) {
        if isOpen, animates, self.isOpen == false {
            openingStart = CACurrentMediaTime()
        } else if !isOpen || !animates {
            openingStart = nil
        }
        let changed = self.isOpen != isOpen || self.style != style
            || (!animates && diaphragm.layer.animation(forKey: "entry_open") != nil)
        self.isOpen = isOpen
        self.style = style
        if changed { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty, let isOpen else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let iris = diaphragm.layer
        iris.frame = bounds
        iris.removeAnimation(forKey: "entry_open")
        layer.backgroundColor = isOpen ? nil : UIColor(white: style == .dark ? 0.10 : 0.56, alpha: 1).cgColor
        iris.opacity = isOpen ? 0 : 1
        if !isOpen {
            diaphragm.setStyle(style)
            diaphragm.showClosed()
        } else if let openingStart, CACurrentMediaTime() - openingStart < Self.openingDuration {
            diaphragm.setStyle(style)
            diaphragm.animate(at: openingStart, duration: Self.openingDuration)
            // The iris remains visible for the opening stroke. Its model layer
            // is already transparent so the cover has no steady-state cost.
            let visibility = CABasicAnimation(keyPath: "opacity")
            visibility.fromValue = 1
            visibility.toValue = 1
            visibility.beginTime = iris.convertTime(openingStart, from: nil)
            visibility.duration = Self.openingDuration
            visibility.fillMode = .backwards
            iris.add(visibility, forKey: "entry_open")
        }
    }
}
