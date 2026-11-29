import SwiftUI
import UIKit

struct PhotoCropCanvas: UIViewRepresentable {
    static let backdrop = UIColor { $0.userInterfaceStyle == .dark ? .black : UIColor(white: 249 / 255, alpha: 1) }
    nonisolated static func viewport(in size: CGSize) -> CGSize {
        CGSize(width: max(0, size.width - 18), height: max(0, size.height - 16))
    }

    let image: UIImage
    @Binding var crop: PhotoEditCrop
    let renderedCrop: PhotoEditCrop
    let adjustingGeometry: Bool

    func makeUIView(context: Context) -> CropView { CropView() }
    func updateUIView(_ view: CropView, context: Context) {
        view.update(image: image, crop: crop, renderedCrop: renderedCrop, adjustingGeometry: adjustingGeometry) { crop = $0 }
    }

    final class CropView: UIView {
        private struct Projection {
            let scale: CGFloat
            let origin: CGPoint
            func project(_ rect: CGRect) -> CGRect {
                CGRect(x: origin.x + rect.minX * scale, y: origin.y + rect.minY * scale,
                       width: rect.width * scale, height: rect.height * scale)
            }
        }

        private enum Handle {
            case corner(PhotoCropCorner), edge(PhotoCropEdge)

            func location(in frame: CGRect) -> CGPoint {
                switch self {
                case .corner(let corner): corner.point(in: frame)
                case .edge(.top): CGPoint(x: frame.midX, y: frame.minY)
                case .edge(.bottom): CGPoint(x: frame.midX, y: frame.maxY)
                case .edge(.left): CGPoint(x: frame.minX, y: frame.midY)
                case .edge(.right): CGPoint(x: frame.maxX, y: frame.midY)
                }
            }

            var label: LocalizedStringResource {
                switch self {
                case .corner(.topLeft): "Top left crop handle"
                case .corner(.topRight): "Top right crop handle"
                case .corner(.bottomLeft): "Bottom left crop handle"
                case .corner(.bottomRight): "Bottom right crop handle"
                case .edge(.left): "Left crop handle"
                case .edge(.right): "Right crop handle"
                case .edge(.top): "Top crop handle"
                case .edge(.bottom): "Bottom crop handle"
                }
            }
        }

        private let scene = UIView()
        private let photo = UIImageView()
        private let shade = CAShapeLayer(), border = CAShapeLayer(), grid = CAShapeLayer(), handles = CAShapeLayer()
        private let lock = UIButton(type: .system)
        private var displayedLock: Bool?
        private lazy var zoomControl = CropAdjustableElement(accessibilityContainer: self)
        private lazy var accessibleHandles = (PhotoCropCorner.allCases.map(Handle.corner) + PhotoCropEdge.allCases.map(Handle.edge)).map { handle in
            let control = CropAdjustableElement(accessibilityContainer: self)
            control.accessibilityLabel = String(localized: handle.label)
            control.accessibilityTraits = .adjustable
            control.adjust = { [weak self] direction in self?.adjust(handle, by: direction) }
            return (handle, control)
        }
        private var drawingLayers: [CAShapeLayer] { [shade, border, grid, handles] }
        private var crop = PhotoEditCrop()
        private var commit: ((PhotoEditCrop) -> Void)?
        private var start: PhotoEditCrop?
        private var handle: Handle?
        private var heldProjection: Projection?
        private var anchorFrame = CGRect.zero
        private var startPoint = CGPoint.zero
        private var settling: Task<Void, Never>?
        private var adjustingGeometry = false
        private var imageSize: CGSize { photo.image?.size ?? .zero }

        init() {
            super.init(frame: .zero)
            clipsToBounds = true
            addSubview(scene)
            scene.addSubview(photo)
            for layer in drawingLayers { scene.layer.addSublayer(layer) }
            shade.fillRule = .evenOdd
            for layer in [border, grid, handles] { layer.fillColor = nil }
            border.lineWidth = 1
            grid.strokeColor = UIColor.white.withAlphaComponent(0.72).cgColor
            grid.lineWidth = 0.75
            handles.lineWidth = 3
            configureInk()
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: CropView, _) in
                view.configureInk()
            }
            lock.tintColor = .white
            lock.layer.shadowColor = UIColor.black.cgColor
            lock.layer.shadowOpacity = 0.65
            lock.layer.shadowRadius = 3
            lock.layer.shadowOffset = .zero
            lock.addTarget(self, action: #selector(toggleLock), for: .touchUpInside)
            lock.accessibilityIdentifier = "editor.crop.lock"
            scene.addSubview(lock)

            let drag = UIPanGestureRecognizer(target: self, action: #selector(pan))
            drag.maximumNumberOfTouches = 1
            drag.delegate = self
            addGestureRecognizer(drag)
            let zoom = UIPinchGestureRecognizer(target: self, action: #selector(pinch))
            zoom.delegate = self
            addGestureRecognizer(zoom)
            zoomControl.accessibilityLabel = String(localized: "Crop zoom")
            zoomControl.accessibilityIdentifier = "editor.crop.canvas"
            zoomControl.accessibilityTraits = .adjustable
            zoomControl.adjust = { [weak self] amount in
                guard let self else { return }
                crop.zoom = min(4, max(1, crop.zoom + amount * 0.25))
                finish(cancelled: false)
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

        private func configureInk() {
            let ink = UIColor.label.resolvedColor(with: traitCollection).cgColor
            border.strokeColor = ink
            handles.strokeColor = ink
            shade.fillColor = PhotoCropCanvas.backdrop.resolvedColor(with: traitCollection).cgColor
        }

        func update(image: UIImage, crop: PhotoEditCrop, renderedCrop: PhotoEditCrop, adjustingGeometry: Bool, commit: @escaping (PhotoEditCrop) -> Void) {
            self.commit = commit
            self.adjustingGeometry = adjustingGeometry
            // Keep the old photo and frame together until the new orientation is ready.
            guard crop.turns == renderedCrop.turns, crop.flipped == renderedCrop.flipped else { return }
            let previous = self.crop
            let turns = (crop.turns - previous.turns + 4) % 4
            let mirror = crop.flipped != previous.flipped
            let oldFrame = zoomControl.accessibilityFrameInContainerSpace
            let changedFrame = self.crop.selection(in: imageSize) != crop.selection(in: imageSize)
            let animate = start == nil && photo.image === image && changedFrame
            if photo.image !== image { photo.image = image }
            if start == nil {
                if self.crop != crop { clearHold() }
                self.crop = crop
            }
            if (turns != 0 || mirror), !oldFrame.isEmpty, window != nil, !UIAccessibility.isReduceMotionEnabled {
                setNeedsLayout()
                layoutIfNeeded()
                animateOrientation(turns: turns, mirror: mirror, from: oldFrame)
            } else if animate {
                animateLayout()
            } else { setNeedsLayout() }
        }

        private func fit(_ selection: CGRect) -> Projection {
            let viewport = PhotoCropCanvas.viewport(in: bounds.size)
            let scale = min(viewport.width / selection.width, viewport.height / selection.height)
            return Projection(scale: scale, origin: CGPoint(x: bounds.midX - selection.midX * scale,
                                                            y: bounds.midY - selection.midY * scale))
        }

        private func projection(for selected: CGRect) -> Projection {
            guard let heldProjection else { return fit(selected) }
            if handle != nil || start == nil { return heldProjection }
            let scale = anchorFrame.width / selected.width
            return Projection(scale: scale, origin: CGPoint(x: anchorFrame.midX - selected.midX * scale,
                                                            y: anchorFrame.midY - selected.midY * scale))
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard imageSize.width > 0, bounds.width > 18, bounds.height > 16 else { return }
            scene.frame = bounds
            let selected = crop.selection(in: imageSize)
            let mapping = projection(for: selected)
            photo.frame = mapping.project(CGRect(origin: .zero, size: imageSize))
            let frame = mapping.project(selected)
            let mask = UIBezierPath(rect: bounds)
            mask.append(UIBezierPath(rect: frame))
            let lines = UIBezierPath(), grips = UIBezierPath()
            for i in 1...2 {
                let x = frame.minX + frame.width * CGFloat(i) / 3, y = frame.minY + frame.height * CGFloat(i) / 3
                lines.move(to: CGPoint(x: x, y: frame.minY))
                lines.addLine(to: CGPoint(x: x, y: frame.maxY))
                lines.move(to: CGPoint(x: frame.minX, y: y))
                lines.addLine(to: CGPoint(x: frame.maxX, y: y))
            }
            let length = min(17, frame.width / 5, frame.height / 5)
            for corner in PhotoCropCorner.allCases {
                let p = corner.point(in: frame)
                grips.move(to: CGPoint(x: p.x + (corner.left ? length : -length), y: p.y))
                grips.addLine(to: p)
                grips.addLine(to: CGPoint(x: p.x, y: p.y + (corner.top ? length : -length)))
            }
            for x in [frame.minX, frame.maxX] {
                grips.move(to: CGPoint(x: x, y: frame.midY - length / 1.5))
                grips.addLine(to: CGPoint(x: x, y: frame.midY + length / 1.5))
            }
            for y in [frame.minY, frame.maxY] {
                grips.move(to: CGPoint(x: frame.midX - length / 1.5, y: y))
                grips.addLine(to: CGPoint(x: frame.midX + length / 1.5, y: y))
            }
            let active = start != nil || heldProjection != nil || adjustingGeometry
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shade.path = mask.cgPath
            shade.opacity = active ? 0.62 : 1
            border.path = UIBezierPath(rect: frame).cgPath
            grid.path = lines.cgPath
            grid.opacity = active ? 1 : 0
            handles.path = grips.cgPath
            CATransaction.commit()
            lock.frame = CGRect(x: frame.maxX - 52, y: frame.minY + 8, width: 44, height: 44)
            lock.isHidden = frame.width < 100 || frame.height < 80 || start != nil
            let locked = crop.aspect != .freeform
            if displayedLock != locked {
                displayedLock = locked
                let symbol = locked ? "lock.fill" : "lock.open.fill"
                lock.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17)), for: .normal)
                lock.accessibilityLabel = locked ? String(localized: "Unlock aspect ratio") : String(localized: "Lock aspect ratio")
            }
            zoomControl.accessibilityFrameInContainerSpace = frame
            zoomControl.accessibilityValue = crop.zoom.formatted(.number.precision(.fractionLength(1))) + "×"
            for (handle, element) in accessibleHandles {
                let point = handle.location(in: frame)
                element.accessibilityFrameInContainerSpace = CGRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32)
            }
            var elements: [Any] = accessibleHandles.map { $0.1 }
            if !lock.isHidden { elements.append(lock) }
            elements.append(zoomControl)
            accessibilityElements = elements
        }

        private func adjust(_ handle: Handle, by direction: Double) {
            let frame = crop.selection(in: imageSize)
            guard !frame.isEmpty else { return }
            clearHold()
            switch handle {
            case .corner(let corner):
                let delta = CGSize(width: (corner.left ? -1 : 1) * direction * frame.width * 0.05,
                                   height: (corner.top ? -1 : 1) * direction * frame.height * 0.05)
                crop = crop.resizing(corner, translation: delta, in: imageSize)
            case .edge(let edge):
                let length = edge == .top || edge == .bottom ? frame.height : frame.width
                let sign = edge == .top || edge == .left ? -1.0 : 1.0
                crop = crop.resizing(edge, by: sign * direction * length * 0.05, in: imageSize)
            }
            finish(cancelled: false)
        }

        @objc private func toggleLock() {
            crop.changeAspect(to: crop.aspect == .freeform ? .locked : .freeform, in: imageSize)
            commit?(crop)
            setNeedsLayout()
        }

        private func clearHold() {
            settling?.cancel()
            settling = nil
            heldProjection = nil
            handle = nil
        }

        private func begin(at point: CGPoint) {
            layoutIfNeeded()
            let visible = photo.layer.presentation()?.frame ?? photo.frame
            clearHold()
            let mapping = Projection(scale: visible.width / imageSize.width, origin: visible.origin)
            start = crop
            heldProjection = mapping
            anchorFrame = mapping.project(crop.selection(in: imageSize))
            startPoint = point
            photo.layer.removeAllAnimations()
            for layer in drawingLayers { layer.removeAllAnimations() }
        }

        private func hitHandle(_ point: CGPoint) -> Handle? {
            let f = anchorFrame
            guard f.insetBy(dx: -22, dy: -22).contains(point) else { return nil }
            let reach = min(26, f.width / 3, f.height / 3)
            for corner in PhotoCropCorner.allCases {
                let c = corner.point(in: f)
                if abs(c.x - point.x) < reach && abs(c.y - point.y) < reach { return .corner(corner) }
            }
            if abs(point.x - f.minX) < reach { return .edge(.left) }
            if abs(point.x - f.maxX) < reach { return .edge(.right) }
            if abs(point.y - f.minY) < reach { return .edge(.top) }
            if abs(point.y - f.maxY) < reach { return .edge(.bottom) }
            return nil
        }

        private func finish(cancelled: Bool) {
            layoutIfNeeded()
            let resize = handle != nil && !cancelled
            if cancelled, let start { crop = start }
            start = nil
            if !cancelled { commit?(crop) }
            if resize && !UIAccessibility.isReduceMotionEnabled {
                settling = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled, let self else { return }
                    clearHold()
                    animateLayout()
                }
            } else {
                clearHold()
                setNeedsLayout()
            }
        }

        private func animateOrientation(turns: Int, mirror: Bool, from oldFrame: CGRect) {
            let frame = zoomControl.accessibilityFrameInContainerSpace
            let startWidth = turns.isMultiple(of: 2) ? frame.width : frame.height
            guard startWidth > 0 else { return }
            func from(_ key: String, _ start: CGFloat, to end: CGFloat) -> CABasicAnimation {
                let animation = CABasicAnimation(keyPath: key)
                animation.fromValue = start
                animation.toValue = end
                animation.duration = 0.28
                return animation
            }
            let angle = CGFloat(turns == 3 ? -1 : turns) * .pi / 2 * (crop.flipped ? -1 : 1)
            let group = CAAnimationGroup()
            group.animations = [
                from("transform.rotation.z", angle, to: 0),
                from("transform.rotation.y", mirror ? .pi : 0, to: 0),
                from("transform.scale", oldFrame.width / startWidth, to: 1),
                from("position.x", scene.center.x + oldFrame.midX - frame.midX, to: scene.center.x),
                from("position.y", scene.center.y + oldFrame.midY - frame.midY, to: scene.center.y)
            ]
            group.duration = 0.28
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            scene.layer.add(group, forKey: "cropOrientation")
        }

        private func animateLayout() {
            let paths = drawingLayers.map { $0.presentation()?.path ?? $0.path }
            setNeedsLayout()
            guard !UIAccessibility.isReduceMotionEnabled, window != nil else { return }
            UIView.animate(withDuration: 0.28, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseInOut]) {
                self.layoutIfNeeded()
            }
            for (layer, previous) in zip(drawingLayers, paths) {
                let animation = CABasicAnimation(keyPath: "path")
                animation.fromValue = previous
                animation.toValue = layer.path
                animation.duration = 0.28
                animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.add(animation, forKey: "cropFrame")
            }
        }

        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard imageSize.width > 0 else { return }
            let point = gesture.location(in: self), delta = gesture.translation(in: self)
            switch gesture.state {
            case .began:
                let touch = CGPoint(x: point.x - delta.x, y: point.y - delta.y)
                begin(at: touch)
                handle = hitHandle(touch)
                fallthrough
            case .changed:
                guard let start, let mapping = heldProjection else { return }
                let offset = CGSize(width: delta.x / mapping.scale, height: delta.y / mapping.scale)
                switch handle {
                case .corner(let corner): crop = start.resizing(corner, translation: offset, in: imageSize)
                case .edge(let edge):
                    crop = start.resizing(edge, by: edge == .left || edge == .right ? offset.width : offset.height, in: imageSize)
                case nil:
                    let rect = start.selection(in: imageSize)
                    crop.position(left: rect.minX - offset.width, top: rect.minY - offset.height, in: imageSize)
                }
                setNeedsLayout()
            case .ended: finish(cancelled: false)
            case .cancelled: finish(cancelled: true)
            default: break
            }
        }

        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard imageSize.width > 0 else { return }
            let point = gesture.location(in: self)
            switch gesture.state {
            case .began: begin(at: point)
            case .changed:
                guard let start, let mapping = heldProjection else { return }
                crop.zoom = min(4, max(1, start.zoom * gesture.scale))
                let scale = mapping.scale * crop.zoom / start.zoom
                let frame = crop.selection(in: imageSize)
                crop.position(left: (startPoint.x - mapping.origin.x) / mapping.scale - (point.x - anchorFrame.midX) / scale - frame.width / 2,
                              top: (startPoint.y - mapping.origin.y) / mapping.scale - (point.y - anchorFrame.midY) / scale - frame.height / 2,
                              in: imageSize)
                setNeedsLayout()
            case .ended: finish(cancelled: false)
            case .cancelled: finish(cancelled: true)
            default: break
            }
        }
    }
}

extension PhotoCropCanvas.CropView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }
}

private final class CropAdjustableElement: UIAccessibilityElement {
    var adjust: ((Double) -> Void)?
    override func accessibilityIncrement() { adjust?(1) }
    override func accessibilityDecrement() { adjust?(-1) }
}
