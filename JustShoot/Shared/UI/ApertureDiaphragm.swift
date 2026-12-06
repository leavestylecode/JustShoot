import UIKit

enum ShutterIrisTiming {
    static let closing: TimeInterval = 0.18
    static let closed: TimeInterval = 0.035
    static let opening: TimeInterval = 0.14
    static let earliestOpening = closing + closed
    static let duration = earliestOpening + opening
}

/// Adjacent blades share a curved seam. Their inner lips form the six-sided opening.
struct AperturePose {
    enum Motion { case startup, shutter, entry }
    static let bladeCount = 6
    static let closed = Self(time: 0, radius: 0, rotation: -0.38)
    let time: Double
    let radius: CGFloat
    let rotation: CGFloat

    static func poses(in size: CGSize, motion: Motion) -> [Self] {
        let corner = hypot(size.width, size.height) / 2
        let clearRadius = (corner + 4) / cos(.pi / CGFloat(bladeCount))
        let isShutter = motion == .shutter
        let initialRadius = isShutter ? clearRadius : 36 * (1 - 2 * AppBrand.ringStrokeFraction)
        let closedAt: Double = switch motion {
        case .shutter: ShutterIrisTiming.closing / ShutterIrisTiming.duration
        case .startup, .entry: 0.22
        }
        let opensAt: Double = switch motion {
        case .shutter: ShutterIrisTiming.earliestOpening / ShutterIrisTiming.duration
        case .startup: 0.28
        case .entry: 0
        }
        let opening = (0...12).map { step in
            let t = CGFloat(step) / 12
            let eased = t * t * (3 - 2 * t)
            let travel = motion == .startup ? eased : eased + 0.34 * eased * (1 - eased)
            return Self(time: opensAt + (1 - opensAt) * t, radius: clearRadius * travel,
                        rotation: closed.rotation + 0.92 * t * (2 - t))
        }
        if motion == .entry { return opening }
        return closingPoses(initialRadius: initialRadius, end: closedAt, isShutter: isShutter) + opening
    }

    private static func closingPoses(initialRadius: CGFloat, end: Double, isShutter: Bool) -> [Self] {
        let closingSteps = isShutter ? 8 : 4
        return (0...closingSteps).map { step in
            let t = CGFloat(step) / CGFloat(closingSteps)
            let eased = t * t * (3 - 2 * t)
            // The spring loads at first and drives the last part of the closing stroke.
            let travel = isShutter ? eased * (0.70 + 0.30 * t) : eased
            let turn = isShutter ? 0.92 : 0.60
            return Self(time: end * t, radius: initialRadius * (1 - travel),
                        rotation: closed.rotation + turn * (1 - travel))
        }
    }

    func outline(for index: Int, in size: CGSize) -> (face: CGPath, rim: CGPath) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let reach = hypot(size.width, size.height) * 1.25 + 72
        let sector = 2 * CGFloat.pi / CGFloat(Self.bladeCount)
        func point(from origin: CGPoint, distance: CGFloat, angle: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + distance * cos(angle), y: origin.y + distance * sin(angle))
        }
        func seam(_ index: Int) -> (lip: CGPoint, bend: CGPoint, outer: CGPoint) {
            let base = CGFloat(index % Self.bladeCount) * sector - .pi / 2
            let lip = point(from: center, distance: radius, angle: base + rotation)
            let bend = point(from: lip, distance: (reach - radius) * 0.46,
                             angle: base + rotation + 1.35)
            let outer = point(from: center, distance: reach, angle: base + 0.48)
            return (lip, bend, outer)
        }
        let a = seam(index)
        let b = seam(index + 1)
        let midAngle = (CGFloat(index) + 0.5) * sector - .pi / 2 + rotation
        let lipControl = point(from: center, distance: radius * 0.92, angle: midAngle)
        let rim = CGMutablePath()
        rim.move(to: b.lip)
        rim.addQuadCurve(to: a.lip, control: lipControl)
        rim.addQuadCurve(to: a.outer, control: a.bend)
        let face = CGMutablePath()
        face.addPath(rim)
        face.addLine(to: b.outer)
        face.addQuadCurve(to: b.lip, control: b.bend)
        face.closeSubpath()
        return (face, rim)
    }
}

/// The render server interpolates precomputed blade paths. Each host owns its own layers.
@MainActor
final class ApertureDiaphragm {
    let layer = CALayer()
    private let motion: AperturePose.Motion
    private let blades = (0..<AperturePose.bladeCount).map { _ in CAShapeLayer() }
    private let finishes = (0..<AperturePose.bladeCount).map { _ in CAGradientLayer() }
    private let rims = (0..<AperturePose.bladeCount).map { _ in CAShapeLayer() }
    private var cachedSize = CGSize.zero
    private var cachedMotion: AperturePose.Motion?
    private var keyTimes: [NSNumber] = []
    private var outlines: [[(face: CGPath, rim: CGPath)]] = []

    init(motion: AperturePose.Motion) {
        self.motion = motion
        layer.masksToBounds = true
        for index in blades.indices {
            let finish = finishes[index]
            let angle = CGFloat(index) * .pi / 3 - .pi / 4
            let dx = 0.5 * cos(angle)
            let dy = 0.5 * sin(angle)
            finish.startPoint = CGPoint(x: 0.5 - dx, y: 0.5 - dy)
            finish.endPoint = CGPoint(x: 0.5 + dx, y: 0.5 + dy)
            finish.locations = [0, 0.41, 0.66, 1]
            finish.mask = blades[index]
            layer.addSublayer(finish)
        }
        for rim in rims {
            rim.fillColor = nil
            rim.lineWidth = 0.7
            layer.addSublayer(rim)
        }
    }

    func setStyle(_ style: UIUserInterfaceStyle,
                  applyRim: (UIColor, CAShapeLayer) -> Void = { $1.strokeColor = $0.cgColor }) {
        let dark = style == .dark
        for index in blades.indices {
            // A single raking light picks out the lips of the six satin-finished blades.
            let light = (1 + cos(CGFloat(index) * .pi / 3 - 0.5)) / 2
            if motion != .startup {
                // Silver has a broad reflection and a contact shadow. Graphite catches light at the lip.
                let base = dark ? 0.08 + 0.14 * light : 0.54 + 0.18 * light
                let offsets: [CGFloat] = dark ? [0, 0.05, 0.012, -0.028] : [-0.055, 0.10, 0.045, -0.02]
                finishes[index].colors = offsets.map { UIColor(white: base + $0, alpha: 1).cgColor }
                let rim = dark ? UIColor(white: 0.78, alpha: 0.16 + 0.18 * light)
                               : UIColor(white: 0.16, alpha: 0.20 + 0.14 * light)
                applyRim(rim, rims[index])
                continue
            }
            let base = dark ? 0.09 + 0.10 * light : 0.79 + 0.08 * light
            let highlights: [CGFloat] = dark ? [0, 0.085, 0.018, -0.025] : [0.025, 0.125, 0.045, -0.015]
            finishes[index].colors = highlights.map { offset in
                let v = base + offset
                return UIColor(red: dark ? v * 0.98 : v * 1.01, green: v,
                               blue: dark ? v * 1.07 : v * 0.97, alpha: 1).cgColor
            }
            applyRim(.white.withAlphaComponent(0.16 + 0.32 * light), rims[index])
        }
    }

    func showClosed() {
        for index in blades.indices {
            let outline = AperturePose.closed.outline(for: index, in: layer.bounds.size)
            layoutBlade(at: index)
            blades[index].removeAnimation(forKey: "path")
            rims[index].removeAnimation(forKey: "path")
            blades[index].path = outline.face
            rims[index].path = outline.rim
        }
    }

    private func layoutBlade(at index: Int) {
        finishes[index].frame = layer.bounds
        blades[index].frame = finishes[index].bounds
    }

    func animate(at start: CFTimeInterval, duration: TimeInterval, using motion: AperturePose.Motion? = nil,
                 shutterOpeningOffset: TimeInterval? = nil,
                 delegate: (any CAAnimationDelegate)? = nil) {
        let size = layer.bounds.size
        let motion = motion ?? self.motion
        if size != cachedSize || motion != cachedMotion {
            let poses = AperturePose.poses(in: size, motion: motion)
            keyTimes = poses.map { NSNumber(value: $0.time) }
            outlines = blades.indices.map { index in poses.map { $0.outline(for: index, in: size) } }
            cachedSize = size
            cachedMotion = motion
        }
        // Only the hold changes when the live view resumes. Reuse the blade paths.
        let times = if let shutterOpeningOffset {
            keyTimes.map { key in
                let elapsed = key.doubleValue * ShutterIrisTiming.duration
                let isOpening = elapsed > ShutterIrisTiming.closing + ShutterIrisTiming.closed / 2
                let adjusted = isOpening ? shutterOpeningOffset + elapsed - ShutterIrisTiming.earliestOpening : elapsed
                return NSNumber(value: min(1, adjusted / duration))
            }
        } else { keyTimes }
        func animatePath(_ shape: CAShapeLayer, through paths: [CGPath]) {
            let animation = CAKeyframeAnimation(keyPath: "path")
            animation.values = paths
            animation.keyTimes = times
            animation.duration = duration
            animation.beginTime = shape.convertTime(start, from: nil)
            animation.fillMode = .backwards
            if shape === blades[0] { animation.delegate = delegate }
            shape.path = paths.last
            shape.add(animation, forKey: "path")
        }
        for index in blades.indices {
            layoutBlade(at: index)
            animatePath(blades[index], through: outlines[index].map(\.face))
            animatePath(rims[index], through: outlines[index].map(\.rim))
        }
    }
}
