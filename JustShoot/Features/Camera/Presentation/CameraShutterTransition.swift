import SwiftUI
import UIKit

enum ShutterAnchor: Hashable { case viewfinder, recentPhoto }

struct ShutterAnchors: PreferenceKey {
    static var defaultValue: [ShutterAnchor: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [ShutterAnchor: Anchor<CGRect>], nextValue: () -> [ShutterAnchor: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct ShutterExposure: Identifiable {
    let id: UUID
    var startedAt = CACurrentMediaTime()
    var waitsForLivePreview = false
    var nativeExposureEnded = false
    var previewResumedAt: CFTimeInterval?

    static let latestPreviewDelay: TimeInterval = 0.90
    static let maximumPreviewWait: TimeInterval = 0.80
    static let flightDuration: TimeInterval = 0.42
    static let lifetime = latestPreviewDelay + ShutterIrisTiming.duration + flightDuration

    @MainActor
    func waitForLivePreview(from camera: CameraManager,
                            exposureHasEnded: () -> Bool) async throws -> CFTimeInterval {
        let earliest = startedAt + ShutterIrisTiming.closing + ShutterIrisTiming.closed
        try await Task.sleep(for: .seconds(max(0, earliest - CACurrentMediaTime())))
        let timeout = startedAt + Self.maximumPreviewWait
        while true {
            try Task.checkCancellation()
            let now = CACurrentMediaTime()
            if now >= timeout { return now }
            // Use the graded frame that actually reached the display. A sample
            // buffered before the exposure can arrive late during a native stall.
            if exposureHasEnded(), let frame = camera.previewFrames.presentedFrame,
               frame.generation == camera.diagnosticGeneration,
               frame.capturedAt >= earliest - 0.06, now - frame.capturedAt <= 0.085 {
                return now
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}

/// Resolve both ends in the same overlay, including the iPhone safe-area inset.
struct CameraShutterTransition: ViewModifier {
    let exposure: ShutterExposure?
    let image: UIImage?
    let viewfinderCorner: CGFloat
    let badgeRotation: Angle
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(ShutterAnchors.self) { anchors in
            overlay(anchors: anchors)
        }
    }

    @ViewBuilder
    func overlay(anchors: [ShutterAnchor: Anchor<CGRect>], viewport: CGRect? = nil) -> some View {
        if let exposure {
            GeometryReader { proxy in
                if let frame = viewport ?? anchors[.viewfinder].map({ proxy[$0] }) {
                    ShutterOverlay(exposure: exposure, image: image, viewport: frame,
                        badge: anchors[.recentPhoto].map { proxy[$0] }, corner: viewfinderCorner,
                        rotation: badgeRotation.radians, reduceMotion: reduceMotion)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private struct ShutterOverlay: UIViewRepresentable {
        let exposure: ShutterExposure
        let image: UIImage?
        let viewport: CGRect
        let badge: CGRect?
        let corner: CGFloat
        let rotation: CGFloat
        let reduceMotion: Bool

        func makeUIView(context: Context) -> ShutterTransitionView { ShutterTransitionView() }

        func updateUIView(_ view: ShutterTransitionView, context: Context) {
            view.present(exposure, image: image, viewport: viewport, badge: badge,
                         corner: corner, rotation: rotation, reduceMotion: reduceMotion,
                         style: context.environment.colorScheme == .dark ? .dark : .light)
        }
    }
}

final class ShutterTransitionView: UIView {
    private let photo = CALayer()
    private let viewportMask = CALayer()
    private lazy var diaphragm: ApertureDiaphragm = {
        let blades = ApertureDiaphragm(motion: .shutter)
        viewportMask.addSublayer(blades.layer)
        return blades
    }()
    private var exposureID: UUID?
    private var irisStart: CFTimeInterval = 0
    private var bladeStyle: UIUserInterfaceStyle = .unspecified
    private var usesReducedMotion = false
    private struct Destination: Equatable {
        let badge: CGRect
        let rotation: CGFloat
    }

    private var flightTarget: Destination?
    private var openingTime: CFTimeInterval?
    private var flightStart: CFTimeInterval?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        photo.contentsGravity = .resizeAspectFill
        photo.cornerCurve = .continuous
        photo.masksToBounds = true
        photo.opacity = 0
        layer.addSublayer(photo)
        viewportMask.masksToBounds = true
        viewportMask.cornerCurve = .continuous
        layer.addSublayer(viewportMask)
    }

    required init?(coder: NSCoder) { nil }

    func present(_ exposure: ShutterExposure, image: UIImage?, viewport: CGRect, badge: CGRect?,
                 corner: CGFloat, rotation: CGFloat, reduceMotion: Bool, style: UIUserInterfaceStyle,
                 at now: CFTimeInterval = CACurrentMediaTime()) {
        guard !viewport.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let newExposure = exposureID != exposure.id
        if newExposure {
            exposureID = exposure.id
            // Absorb ordinary display latency into the exposure cue. After a layout
            // stall, give the photographer the full closing stroke again.
            let displayDelay = now - exposure.startedAt
            irisStart = displayDelay <= 1.0 / 30 ? exposure.startedAt : now
        }
        let motionChanged = usesReducedMotion != reduceMotion
        let resized = viewportMask.frame != viewport
        if newExposure || motionChanged {
            usesReducedMotion = reduceMotion
            openingTime = nil
            flightStart = nil
            flightTarget = nil
            photo.removeAllAnimations()
            photo.contents = nil
        }
        let earliestOpening = irisStart + ShutterIrisTiming.closing + ShutterIrisTiming.closed
        let opening = exposure.previewResumedAt.map { max($0, earliestOpening) }
        if newExposure || motionChanged || resized || openingTime != opening {
            openingTime = opening
            viewportMask.removeAllAnimations()
            viewportMask.frame = viewport
            viewportMask.cornerRadius = corner
            guard now < exposure.startedAt + ShutterExposure.lifetime else {
                viewportMask.opacity = 0
                return
            }
            if reduceMotion {
                viewportMask.sublayers?.forEach { $0.isHidden = true }
                viewportMask.backgroundColor = UIColor.black.cgColor
                viewportMask.opacity = 0
                let dim = CAKeyframeAnimation(keyPath: "opacity")
                dim.values = [0, 0.16, 0.16, 0]
                dim.keyTimes = [0, 0.33, 0.55, 1]
                dim.beginTime = viewportMask.convertTime(irisStart, from: nil)
                dim.duration = 0.36
                viewportMask.add(dim, forKey: "dim")
            } else {
                viewportMask.opacity = 1
                viewportMask.backgroundColor = nil
                diaphragm.layer.frame = viewportMask.bounds
                if opening == earliestOpening, now < earliestOpening {
                    // A late layout can receive the resumed preview before its closing stroke is visible.
                    diaphragm.layer.isHidden = false
                    diaphragm.animate(at: irisStart, duration: ShutterIrisTiming.duration)
                } else if let opening, exposure.waitsForLivePreview {
                    diaphragm.layer.isHidden = now >= opening + ShutterIrisTiming.opening
                    if !diaphragm.layer.isHidden {
                        diaphragm.animate(at: opening, duration: ShutterIrisTiming.opening, using: .entry)
                    }
                } else if exposure.waitsForLivePreview {
                    diaphragm.layer.isHidden = false
                    diaphragm.animate(at: irisStart, duration: ShutterIrisTiming.closing, using: .shutterClosing)
                } else {
                    diaphragm.layer.isHidden = now >= irisStart + ShutterIrisTiming.duration
                    if !diaphragm.layer.isHidden {
                        diaphragm.animate(at: irisStart, duration: ShutterIrisTiming.duration)
                    }
                }
            }
        }
        if !reduceMotion, bladeStyle != style {
            bladeStyle = style
            diaphragm.setStyle(style)
            let foreground = style == .dark ? UIColor.white : UIColor.black
            photo.borderColor = foreground.withAlphaComponent(0.12).cgColor
        }
        let irisClear = exposure.waitsForLivePreview ? opening.map { $0 + ShutterIrisTiming.opening }
            : irisStart + ShutterIrisTiming.duration
        guard !reduceMotion, let irisClear, let badge, !badge.isEmpty else { return }
        let target = Destination(badge: badge, rotation: rotation)
        let retargeting = flightTarget != nil
        guard target != flightTarget || resized else { return }
        let depart = flightStart ?? max(now, irisClear)
        if !retargeting {
            guard depart + ShutterExposure.flightDuration <= exposure.startedAt + ShutterExposure.lifetime,
                  let pixels = image?.cgImage else { return }
            photo.contents = pixels
        }

        flightStart = depart
        let arrival = depart + ShutterExposure.flightDuration
        let inFlight = retargeting && now > depart
        let start = inFlight ? now : depart
        let visible = inFlight ? photo.presentation() : nil
        fly(from: viewport, corner: corner, presentation: visible, to: target,
            start: start, duration: max(0, arrival - start))
        flightTarget = target
        if !retargeting { revealPhoto(at: depart) }
    }

    private func fly(from source: CGRect, corner: CGFloat, presentation: CALayer?, to target: Destination,
                     start: CFTimeInterval, duration: CFTimeInterval) {
        // The frozen shot travels as a small card below center. Live content
        // remains visible even when the thumbnail arrives after the iris opens.
        let scale = min(0.38, 148 / max(source.width, source.height))
        // The pixels are upright in photo coordinates. Keep the card aligned with the
        // held device while preserving the viewfinder footprint in window coordinates.
        let sideways = abs(sin(target.rotation)) > 0.5
        let card = CGSize(width: (sideways ? source.height : source.width) * scale,
                          height: (sideways ? source.width : source.height) * scale)
        let origin = presentation?.position ?? CGPoint(x: source.midX, y: source.minY + source.height * 0.68)
        let initialBounds = presentation?.bounds ?? CGRect(origin: .zero, size: card)
        let initialCorner = presentation?.cornerRadius ?? max(8, corner)
        let angle = presentation.map { atan2($0.transform.m12, $0.transform.m11) } ?? target.rotation
        let turn = atan2(sin(target.rotation - angle), cos(target.rotation - angle))
        let destination = CGPoint(x: target.badge.midX, y: target.badge.midY)
        let finalBounds = CGRect(origin: .zero, size: target.badge.size)
        photo.position = destination
        photo.bounds = finalBounds
        photo.cornerRadius = RecentPhotosBadge.cornerRadius
        photo.transform = CATransform3DMakeRotation(target.rotation, 0, 0, 1)
        guard duration > 0 else {
            photo.removeAnimation(forKey: "flight")
            return
        }

        // Shrink away from the finder first. Bend toward the actual badge, including the right iPad grip.
        let dx = destination.x - origin.x
        let dy = destination.y - origin.y
        let control = CGPoint(x: origin.x + dx / 2 + min(32, max(-32, dx * 0.18)),
                              y: origin.y + dy / 2 - min(32, max(-32, dy * 0.18)))
        let path = CGMutablePath()
        path.move(to: origin)
        path.addQuadCurve(to: destination, control: control)
        let movement = CAKeyframeAnimation(keyPath: "position")
        movement.path = path
        movement.duration = duration
        let continuing = CAMediaTimingFunction(name: .easeOut)
        movement.timingFunction = presentation == nil ? CAMediaTimingFunction(controlPoints: 0.38, 0, 0.32, 1) : continuing

        func travel(_ key: String, from: Any, to: Any, easing: CAMediaTimingFunction) -> CABasicAnimation {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.timingFunction = presentation == nil ? easing : continuing
            animation.duration = duration
            return animation
        }

        let fold = CAMediaTimingFunction(controlPoints: 0.26, 0.04, 0.27, 1)
        let align = CAMediaTimingFunction(controlPoints: 0.54, 0, 0.34, 1)
        let edge = CAKeyframeAnimation(keyPath: "borderWidth")
        edge.values = [presentation?.borderWidth ?? 0, 0.5, 0.5, 0]
        edge.keyTimes = [0, 0.18, 0.86, 1]
        edge.duration = duration
        let flight = CAAnimationGroup()
        flight.animations = [
            movement,
            travel("bounds", from: initialBounds, to: finalBounds, easing: fold),
            travel("cornerRadius", from: initialCorner, to: photo.cornerRadius, easing: fold),
            travel("transform.rotation.z", from: angle, to: angle + turn, easing: align),
            edge
        ]
        flight.beginTime = photo.convertTime(start, from: nil)
        flight.duration = duration
        flight.fillMode = .backwards
        photo.add(flight, forKey: "flight")
    }

    private func revealPhoto(at start: CFTimeInterval) {
        let duration = ShutterExposure.flightDuration
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, 1, 1, 0]
        opacity.keyTimes = [0, 0.16, 0.86, 1]
        opacity.beginTime = photo.convertTime(start, from: nil)
        opacity.duration = duration
        photo.add(opacity, forKey: "reveal")
    }
}
