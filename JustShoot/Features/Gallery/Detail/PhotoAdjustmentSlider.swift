import SwiftUI
import UIKit

/// Keep the system thumb, touch tracking and VoiceOver adjustments over a full-range color scale.
struct PhotoAdjustmentSlider: UIViewRepresentable {
    enum Kind {
        case exposure, hue, tint

        var label: LocalizedStringResource {
            switch self {
            case .exposure: "Exposure compensation"
            case .hue: "Hue"
            case .tint: "Tint"
            }
        }

        var limit: Double {
            switch self {
            case .exposure: 3
            case .hue: 180
            case .tint: 100
            }
        }

        var colors: [UIColor] {
            switch self {
            case .hue: [.cyan, .systemBlue, .magenta, .systemRed, .systemYellow, .systemGreen, .cyan]
            case .tint: [.magenta, .systemGray3, .systemGreen]
            case .exposure: [.darkGray, .systemGray3, .lightGray]
            }
        }

        func quantize(_ number: Double) -> Double {
            let steps = self == .exposure ? 10.0 : 1.0
            return min(limit, max(-limit, (number * steps).rounded() / steps))
        }

        func reading(_ number: Double) -> String {
            let unit = self == .exposure ? " EV" : self == .hue ? "°" : ""
            return number.formatted(.number.precision(.fractionLength(0...1))) + unit
        }
    }

    let kind: Kind
    @Binding var value: Double
    @Environment(\.isEnabled) private var isEnabled

    func makeUIView(context: Context) -> Track {
        let slider = Track()
        slider.minimumValue = -Float(kind.limit)
        slider.maximumValue = Float(kind.limit)
        slider.colors = kind.colors
        slider.accessibilityLabel = String(localized: kind.label)
        slider.addAction(UIAction { [weak slider] _ in
            guard let slider else { return }
            let next = kind.quantize(Double(slider.value))
            if value != next { value = next }
        }, for: .valueChanged)
        return slider
    }

    func updateUIView(_ slider: Track, context: Context) {
        slider.value = Float(value)
        slider.accessibilityValue = kind.reading(value)
        slider.isEnabled = isEnabled
    }

    final class Track: UISlider {
        var colors: [UIColor] = []
        private let gradient = CAGradientLayer()
        private let zero = CALayer()

        init() {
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

        override func layoutSubviews() {
            super.layoutSubviews()
            let track = trackRect(forBounds: bounds)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradient.frame = CGRect(x: track.minX, y: track.midY - 2.5, width: track.width, height: 5)
            let ordered = effectiveUserInterfaceLayoutDirection == .rightToLeft ? Array(colors.reversed()) : colors
            gradient.colors = ordered.map { $0.resolvedColor(with: traitCollection).cgColor }
            zero.frame = CGRect(x: gradient.bounds.midX - 0.5, y: 0, width: 1, height: 5)
            zero.backgroundColor = UIColor.label.resolvedColor(with: traitCollection).cgColor
            CATransaction.commit()
        }
    }
}
