import SwiftUI
import UIKit

struct CameraFocusOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let point: CGPoint
    let viewport: CGSize
    let orientation: UIDeviceOrientation
    var picker: CGRect? = nil
    let revision: Int
    let exposure: Float
    let exposureRange: CameraExposureRange
    let temperature: Float
    let showsTemperature: Bool
    let adjustingExposure: Bool
    let adjustingTemperature: Bool

    var body: some View {
        let layout = CameraFocusOverlayLayout(point: point, viewport: viewport, orientation: orientation,
            picker: picker, showsTemperature: showsTemperature)
        ZStack {
            FocusReticle()
                .id(revision)
                .transition(.opacity)
                .position(point)

            FocusAdjustmentRail(kind: .exposure, bias: exposure, fraction: exposureRange.fraction(exposure),
                adjusting: adjustingExposure, flipped: layout.exposure.flipped)
                .rotationEffect(layout.rotation)
                .position(layout.exposure.center)
                .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: orientation)

            Group {
                if let placement = layout.temperature {
                    FocusAdjustmentRail(kind: .temperature, bias: temperature,
                        fraction: temperature / CameraWhiteBalanceCompensation.range.upperBound,
                        adjusting: adjustingTemperature, flipped: placement.flipped)
                        .rotationEffect(layout.rotation)
                        .position(placement.center)
                        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: orientation)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showsTemperature)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    static func reading(_ bias: Float) -> String {
        bias.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false)))
    }
}

private struct FocusReticle: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var settled = false

    var body: some View {
        let stroke = StrokeStyle(lineWidth: settled ? 1.5 : 1.15, lineCap: .round, lineJoin: .round)
        FocusCorners()
            .stroke(FocusAdjustmentRail.ivory, style: stroke)
            .shadow(color: .black.opacity(0.85), radius: 1.5, y: 0.5)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: settled)
            .frame(width: CameraFocusOverlayLayout.reticleSize, height: CameraFocusOverlayLayout.reticleSize)
            .scaleEffect(appeared || reduceMotion ? 1 : 1.18)
            .opacity(appeared ? 1 : 0)
            .onAppear {
                withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.22)) {
                    appeared = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .focusDidComplete)) { _ in settled = true }
    }
}

private struct FocusCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let length: CGFloat = 12
        let radius: CGFloat = 4
        var path = Path()
        for (x, dx) in [(rect.minX, CGFloat(1)), (rect.maxX, CGFloat(-1))] {
            for (y, dy) in [(rect.minY, CGFloat(1)), (rect.maxY, CGFloat(-1))] {
                path.move(to: CGPoint(x: x, y: y + dy * length))
                path.addLine(to: CGPoint(x: x, y: y + dy * radius))
                path.addQuadCurve(to: CGPoint(x: x + dx * radius, y: y), control: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + dx * length, y: y))
            }
        }
        return path
    }
}

private struct FocusAdjustmentRail: View {
    enum Kind {
        case exposure, temperature

        var size: CGSize {
            switch self {
            case .exposure: CGSize(width: 40, height: 76)
            case .temperature: CGSize(width: 76, height: 28)
            }
        }
    }

    static let ivory = Color(red: 1, green: 0.91, blue: 0.69)
    private static let length: CGFloat = 68
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let kind: Kind
    let bias: Float
    let fraction: Float
    let adjusting: Bool
    let flipped: Bool

    var body: some View {
        let vertical = kind == .exposure
        let size = kind.size
        let layout = vertical ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            if flipped { annotation }
            track
                .rotationEffect(.degrees(vertical ? -90 : 0))
                .frame(width: vertical ? 10 : size.width, height: vertical ? size.height : 10)
            if !flipped { annotation }
        }
        .frame(width: size.width, height: size.height)
        .environment(\.layoutDirection, .leftToRight)
    }

    private var track: some View {
        let colors: [Color] = kind == .exposure
            ? [Self.ivory.opacity(0.44), Self.ivory.opacity(0.94)]
            : [Color(red: 0.49, green: 0.73, blue: 0.96), Self.ivory.opacity(0.68), Color(red: 1, green: 0.74, blue: 0.44)]

        return ZStack {
            Capsule().fill(.black.opacity(0.48)).frame(width: Self.length + 1, height: 3.5)
            Capsule().fill(.linearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                .frame(width: Self.length, height: 2)
            Capsule().fill(Self.ivory.opacity(0.82)).frame(width: 1, height: 5)
                .shadow(color: .black.opacity(0.7), radius: 1)
            Circle()
                .fill(Color(white: 0.15).opacity(0.85))
                .overlay { Circle().strokeBorder(Self.ivory, lineWidth: 1.5) }
                .frame(width: 7.5, height: 7.5)
                .shadow(color: .black.opacity(0.7), radius: 1, y: 0.5)
                .scaleEffect(adjusting && !reduceMotion ? 1.2 : 1)
                .offset(x: CGFloat(fraction) * Self.length / 2)
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: adjusting)
                .animation(reduceMotion || adjusting ? nil : .easeOut(duration: 0.12), value: fraction)
        }
        .frame(width: 76, height: 10)
    }

    private var annotation: some View {
        let showsReading = adjusting || abs(bias) >= 0.05
        return Group {
            if showsReading {
                Text(verbatim: CameraFocusOverlay.reading(bias))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else {
                Image(systemName: kind == .exposure ? "sun.max" : "thermometer.medium")
            }
        }
        .contentTransition(.opacity)
        .font(.system(.caption2, design: .monospaced, weight: .semibold))
        .foregroundStyle(Self.ivory)
        .shadow(color: .black.opacity(0.92), radius: 1.5, y: 0.5)
        .frame(width: kind == .exposure ? 30 : 76, height: kind == .exposure ? 76 : 18)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsReading)
    }
}

struct CameraFocusOverlayLayout {
    struct Placement {
        let frame: CGRect
        let flipped: Bool
        var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
    }

    static let reticleSize: CGFloat = 64
    let rotation: Angle
    let exposure: Placement
    let temperature: Placement?

    init(point: CGPoint, viewport: CGSize, orientation: UIDeviceOrientation,
         picker: CGRect? = nil, showsTemperature: Bool) {
        let toLocal: CGAffineTransform = switch orientation {
        case .portraitUpsideDown:
            CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: viewport.width, ty: viewport.height)
        case .landscapeLeft:
            CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: viewport.width)
        case .landscapeRight:
            CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: viewport.height, ty: 0)
        default:
            .identity
        }
        let toScreen = toLocal.inverted()
        rotation = .radians(atan2(toScreen.b, toScreen.a))

        let bounds = CGRect(origin: .zero, size: viewport).applying(toLocal).insetBy(dx: 4, dy: 4)
        let focus = point.applying(toLocal)
        let half = Self.reticleSize / 2
        let reticle = CGRect(x: focus.x - half, y: focus.y - half, width: Self.reticleSize, height: Self.reticleSize)
        let obstacles = [reticle] + (picker.map { [$0.applying(toLocal)] } ?? [])
        let ev = Self.place(.exposure, focus: focus, bounds: bounds, obstacles: obstacles)
        exposure = Placement(frame: ev.frame.applying(toScreen), flipped: ev.flipped)

        if showsTemperature {
            let warmth = Self.place(.temperature, focus: focus, bounds: bounds, obstacles: obstacles + [ev.frame])
            temperature = Placement(frame: warmth.frame.applying(toScreen), flipped: warmth.flipped)
        } else {
            temperature = nil
        }
    }

    private static func place(_ kind: FocusAdjustmentRail.Kind, focus: CGPoint, bounds: CGRect,
                              obstacles: [CGRect]) -> Placement {
        let size = kind.size
        let distance = reticleSize / 2 + 8
        let vertical = kind == .exposure

        func clamp(_ origin: CGPoint) -> CGPoint {
            CGPoint(x: min(max(origin.x, bounds.minX), max(bounds.minX, bounds.maxX - size.width)),
                    y: min(max(origin.y, bounds.minY), max(bounds.minY, bounds.maxY - size.height)))
        }

        func valid(_ rect: CGRect) -> Bool {
            bounds.contains(rect) && !obstacles.contains { $0.intersects(rect) }
        }

        let placements = [false, true].map { flipped in
            let offset = flipped ? -distance - (vertical ? size.width : size.height) : distance
            let proposed = CGPoint(x: focus.x + (vertical ? offset : -size.width / 2),
                                   y: focus.y + (vertical ? -size.height / 2 : offset))
            let fitted = clamp(proposed)
            let origin = vertical ? CGPoint(x: proposed.x, y: fitted.y) : CGPoint(x: fitted.x, y: proposed.y)
            return Placement(frame: CGRect(origin: origin, size: size), flipped: flipped)
        }
        if let placed = placements.first(where: { valid($0.frame) }) { return placed }

        // At a corner, the nearest free position can be bounded by two different obstacles.
        var xOrigins = placements.map { $0.frame.minX } + [bounds.minX, bounds.maxX - size.width]
        var yOrigins = placements.map { $0.frame.minY } + [bounds.minY, bounds.maxY - size.height]
        for obstacle in obstacles {
            xOrigins.append(contentsOf: [obstacle.minX - size.width - 4, obstacle.maxX + 4])
            yOrigins.append(contentsOf: [obstacle.minY - size.height - 4, obstacle.maxY + 4])
        }

        var nearest: CGRect?
        var nearestDistance = CGFloat.infinity
        for x in xOrigins {
            for y in yOrigins {
                let frame = CGRect(origin: clamp(CGPoint(x: x, y: y)), size: size)
                guard valid(frame) else { continue }
                let distance = hypot(frame.midX - focus.x, frame.midY - focus.y)
                guard distance < nearestDistance else { continue }
                nearest = frame
                nearestDistance = distance
            }
        }
        if let nearest {
            let flipped = vertical ? nearest.midX < focus.x : nearest.midY < focus.y
            return Placement(frame: nearest, flipped: flipped)
        }

        let fallback = placements[1]
        return Placement(frame: CGRect(origin: clamp(fallback.frame.origin), size: size), flipped: fallback.flipped)
    }
}
