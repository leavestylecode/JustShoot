import SwiftUI
import UIKit

struct PhotoCropCanvas: UIViewRepresentable {
    let image: UIImage
    @Binding var crop: PhotoEditCrop

    func makeUIView(context: Context) -> CropView { CropView() }
    func updateUIView(_ view: CropView, context: Context) {
        view.update(image: image, crop: crop) { crop = $0 }
    }

    final class CropView: UIView {
        private let photo = UIImageView()
        private let shade = CAShapeLayer(), grid = CAShapeLayer(), handles = CAShapeLayer()
        private var crop = PhotoEditCrop()
        private var commit: ((PhotoEditCrop) -> Void)?
        private var start: PhotoEditCrop?
        private var corner: PhotoCropCorner?
        private var startPoint = CGPoint.zero
        private var imageSize: CGSize { photo.image?.size ?? .zero }

        init() {
            super.init(frame: .zero)
            clipsToBounds = true
            addSubview(photo)
            for layer in [shade, grid, handles] { self.layer.addSublayer(layer) }
            shade.fillRule = .evenOdd
            shade.fillColor = UIColor.black.withAlphaComponent(0.62).cgColor
            for layer in [grid, handles] {
                layer.fillColor = nil
                layer.strokeColor = UIColor.white.cgColor
            }
            grid.lineWidth = 0.8
            handles.lineWidth = 3
            let drag = UIPanGestureRecognizer(target: self, action: #selector(pan))
            drag.maximumNumberOfTouches = 1
            addGestureRecognizer(drag)
            addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch)))
            isAccessibilityElement = true
            accessibilityLabel = String(localized: "Crop zoom")
            accessibilityTraits = .adjustable
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

        func update(image: UIImage, crop: PhotoEditCrop, commit: @escaping (PhotoEditCrop) -> Void) {
            self.commit = commit
            if photo.image !== image { photo.image = image }
            if start == nil { self.crop = crop }
            setNeedsLayout()
        }

        /// During a corner drag the image stays still. For pan and pinch the frame stays still.
        private func projection(for selection: CGRect) -> (scale: CGFloat, origin: CGPoint) {
            let viewport = bounds.insetBy(dx: 20, dy: 16)
            let scale = min(viewport.width / selection.width, viewport.height / selection.height)
            return (scale, CGPoint(x: bounds.midX - selection.midX * scale, y: bounds.midY - selection.midY * scale))
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard imageSize.width > 0, bounds.width > 40, bounds.height > 32 else { return }
            let selected = crop.selection(in: imageSize)
            let reference = (start ?? crop).selection(in: imageSize)
            let base = projection(for: reference)
            let scale = corner == nil ? base.scale * reference.width / selected.width : base.scale
            let origin = corner == nil
                ? CGPoint(x: bounds.midX - selected.midX * scale, y: bounds.midY - selected.midY * scale)
                : base.origin
            photo.frame = CGRect(origin: origin, size: CGSize(width: imageSize.width * scale, height: imageSize.height * scale))
            let frame = CGRect(x: origin.x + selected.minX * scale, y: origin.y + selected.minY * scale,
                               width: selected.width * scale, height: selected.height * scale)
            let mask = UIBezierPath(rect: bounds)
            mask.append(UIBezierPath(rect: frame))
            let lines = UIBezierPath(rect: frame), corners = UIBezierPath()
            for i in 1...2 {
                let x = frame.minX + frame.width * CGFloat(i) / 3, y = frame.minY + frame.height * CGFloat(i) / 3
                lines.move(to: CGPoint(x: x, y: frame.minY))
                lines.addLine(to: CGPoint(x: x, y: frame.maxY))
                lines.move(to: CGPoint(x: frame.minX, y: y))
                lines.addLine(to: CGPoint(x: frame.maxX, y: y))
            }
            for corner in PhotoCropCorner.allCases {
                let p = corner.point(in: frame)
                let length = min(18, frame.width / 4, frame.height / 4)
                corners.move(to: CGPoint(x: p.x + (corner.left ? length : -length), y: p.y))
                corners.addLine(to: p)
                corners.addLine(to: CGPoint(x: p.x, y: p.y + (corner.top ? length : -length)))
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shade.path = mask.cgPath
            grid.path = lines.cgPath
            handles.path = corners.cgPath
            CATransaction.commit()
            accessibilityValue = crop.zoom.formatted(.number.precision(.fractionLength(1))) + "×"
        }

        private func finish(cancelled: Bool) {
            layoutIfNeeded()
            let recenters = corner != nil && !cancelled && !UIAccessibility.isReduceMotionEnabled
            let paths = [shade, grid, handles].map { $0.path }
            if cancelled, let start { crop = start }
            self.start = nil
            corner = nil
            if !cancelled { commit?(crop) }
            setNeedsLayout()
            guard recenters else { return }
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                self.layoutIfNeeded()
            }
            for (layer, previous) in zip([shade, grid, handles], paths) {
                let animation = CABasicAnimation(keyPath: "path")
                animation.fromValue = previous
                animation.toValue = layer.path
                animation.duration = 0.22
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(animation, forKey: "cropFrame")
            }
        }

        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard imageSize.width > 0 else { return }
            let p = gesture.location(in: self), delta = gesture.translation(in: self)
            switch gesture.state {
            case .began:
                start = crop
                let rect = crop.selection(in: imageSize), mapping = projection(for: rect)
                let touch = CGPoint(x: p.x - delta.x, y: p.y - delta.y)
                corner = PhotoCropCorner.allCases.min { a, b in
                    distance(a, touch, rect, mapping) < distance(b, touch, rect, mapping)
                }.flatMap { distance($0, touch, rect, mapping) <= 36 ? $0 : nil }
                fallthrough
            case .changed:
                guard let start else { return }
                let rect = start.selection(in: imageSize), scale = projection(for: rect).scale
                if let corner {
                    crop = start.resizing(corner, translation: CGSize(width: delta.x / scale, height: delta.y / scale), in: imageSize)
                } else {
                    crop.position(left: rect.minX - delta.x / scale, top: rect.minY - delta.y / scale, in: imageSize)
                }
                setNeedsLayout()
            case .ended: finish(cancelled: false)
            case .cancelled, .failed: finish(cancelled: true)
            default: break
            }
        }

        private func distance(_ corner: PhotoCropCorner, _ touch: CGPoint, _ rect: CGRect,
                              _ mapping: (scale: CGFloat, origin: CGPoint)) -> CGFloat {
            let point = corner.point(in: rect)
            return hypot(point.x * mapping.scale + mapping.origin.x - touch.x,
                         point.y * mapping.scale + mapping.origin.y - touch.y)
        }

        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard imageSize.width > 0 else { return }
            let point = gesture.location(in: self)
            switch gesture.state {
            case .began:
                start = crop
                startPoint = point
                corner = nil
            case .changed:
                guard let start else { return }
                let original = start.selection(in: imageSize), mapping = projection(for: original)
                crop.zoom = min(4, max(1, start.zoom * gesture.scale))
                let scale = mapping.scale * crop.zoom / start.zoom
                let frame = crop.selection(in: imageSize)
                crop.position(left: (startPoint.x - mapping.origin.x) / mapping.scale - (point.x - bounds.midX) / scale - frame.width / 2,
                              top: (startPoint.y - mapping.origin.y) / mapping.scale - (point.y - bounds.midY) / scale - frame.height / 2,
                              in: imageSize)
                setNeedsLayout()
            case .ended: finish(cancelled: false)
            case .cancelled, .failed: finish(cancelled: true)
            default: break
            }
        }

        override func accessibilityIncrement() { crop.zoom = min(4, crop.zoom + 0.25); finish(cancelled: false) }
        override func accessibilityDecrement() { crop.zoom = max(1, crop.zoom - 0.25); finish(cancelled: false) }
    }
}
