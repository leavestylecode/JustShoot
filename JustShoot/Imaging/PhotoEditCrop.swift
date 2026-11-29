import CoreGraphics
import Foundation

enum PhotoCropAspect: String, Codable, CaseIterable {
    case original, freeform, locked, square, portrait, landscape, wide, tall
    case wallpaper, fiveFour, sevenFive, fiveThree, threeTwo

    var ratio: CGFloat? {
        switch self {
        case .original, .freeform, .locked, .wallpaper: nil
        case .fiveFour: 5 / 4
        case .sevenFive: 7 / 5
        case .fiveThree: 5 / 3
        case .threeTwo: 3 / 2
        case .square: 1
        case .portrait: 3 / 4
        case .landscape: 4 / 3
        case .wide: 16 / 9
        case .tall: 9 / 16
        }
    }

    var label: String {
        switch self {
        case .original: String(localized: "Original aspect ratio")
        case .freeform: String(localized: "Freeform")
        case .locked: String(localized: "Locked ratio")
        case .square: String(localized: "Square")
        case .wallpaper: String(localized: "Wallpaper")
        case .fiveFour: "5:4"
        case .sevenFive: "7:5"
        case .fiveThree: "5:3"
        case .threeTwo: "3:2"
        case .portrait: "3:4"
        case .landscape: "4:3"
        case .wide: "16:9"
        case .tall: "9:16"
        }
    }
}

enum PhotoCropAxis: String, CaseIterable, Codable, Sendable {
    case straighten, vertical, horizontal

    var key: WritableKeyPath<PhotoEditCrop, Double> {
        switch self {
        case .straighten: \.straighten
        case .vertical: \.verticalPerspective
        case .horizontal: \.horizontalPerspective
        }
    }

    var limit: Double { self == .straighten ? 45 : 30 }
}

struct PhotoEditCrop: Codable, Hashable, Sendable {
    var aspect = PhotoCropAspect.original
    var turns = 0
    var zoom = 1.0
    // Position within the available travel, measured from the top left.
    var x = 0.5
    var y = 0.5

    var freeRatio: CGFloat?
    var flipped = false
    var straighten = 0.0

    var disabledAxes: Set<PhotoCropAxis> = []
    var verticalPerspective = 0.0
    var horizontalPerspective = 0.0

    var usesExtendedGeometry: Bool {
        (aspect == .original && freeRatio != nil) || !disabledAxes.isEmpty || verticalPerspective != 0 || horizontalPerspective != 0 ||
            [.wallpaper, .fiveFour, .sevenFive, .fiveThree, .threeTwo].contains(aspect)
    }

    /// Continuous, top-left coordinates for gestures. Round only at the output resolution.
    func selection(in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let ratio = (freeRatio ?? aspect.ratio) ?? size.width / size.height
        let frame = CameraFraming.centeredCrop(in: CGRect(origin: .zero, size: size), aspect: ratio, zoom: zoom)
        return CGRect(x: (size.width - frame.width) * x, y: (size.height - frame.height) * y,
                      width: frame.width, height: frame.height)
    }

    /// Switching the lock or selecting a preset with identical bounds changes editing constraints only.
    func matchesFraming(of other: Self, in size: CGSize?) -> Bool {
        if self == other { return true }
        guard let size, size.width > 0, size.height > 0,
              turns == other.turns, flipped == other.flipped, straighten == other.straighten,
              horizontalPerspective == other.horizontalPerspective, verticalPerspective == other.verticalPerspective,
              disabledAxes == other.disabledAxes else { return false }
        let a = selection(in: size), b = other.selection(in: size)
        return abs(a.minX - b.minX) < 0.00001 && abs(a.minY - b.minY) < 0.00001 &&
               abs(a.width - b.width) < 0.00001 && abs(a.height - b.height) < 0.00001
    }

    func rect(in extent: CGRect) -> CGRect {
        guard extent.width >= 1, extent.height >= 1 else { return .zero }
        let selection = selection(in: extent.size)
        let w = max(1, floor(selection.width + 0.000001))
        let h = max(1, floor(selection.height + 0.000001))
        return CGRect(x: extent.minX + round((extent.width - w) * x),
                      y: extent.minY + round((extent.height - h) * (1 - y)), width: w, height: h)
    }

    mutating func changeAspect(to newAspect: PhotoCropAspect, in size: CGSize, ratio: CGFloat? = nil, viewport: CGSize? = nil) {
        let previous = selection(in: size)
        guard !previous.isEmpty else { return }
        let preserveShape = newAspect == .freeform || newAspect == .locked
        freeRatio = ratio ?? (preserveShape ? previous.width / previous.height : nil)
        aspect = newAspect
        if !preserveShape, let viewport, viewport.width > 0, viewport.height > 0 {
            // Keep the subject at its current on-screen magnification when a new
            // preset can reveal more of the source. Zoom in only to fill the frame.
            let ratio = freeRatio ?? aspect.ratio ?? size.width / size.height
            let previousScale = min(viewport.width / previous.width, viewport.height / previous.height)
            let screenWidth = min(viewport.width, viewport.height * ratio)
            zoom = min(4, max(1, min(size.width, size.height * ratio) * previousScale / screenWidth))
        }
        let next = selection(in: size)
        position(left: previous.midX - next.width / 2, top: previous.midY - next.height / 2, in: size)
    }

    mutating func rotateLeft() {
        turns = (turns + 1) % 4
        (x, y) = (y, 1 - x)
        let verticalDisabled = disabledAxes.contains(.vertical)
        if verticalDisabled != disabledAxes.contains(.horizontal) {
            disabledAxes.formSymmetricDifference([.vertical, .horizontal])
        }
        (horizontalPerspective, verticalPerspective) = (verticalPerspective, -horizontalPerspective)
        freeRatio = freeRatio.map { 1 / $0 }
        switch aspect {
        case .portrait: aspect = .landscape
        case .landscape: aspect = .portrait
        case .wide: aspect = .tall
        case .tall: aspect = .wide
        case .fiveFour, .sevenFive, .fiveThree, .threeTwo:
            if let ratio = aspect.ratio {
                if freeRatio == nil { freeRatio = 1 / ratio }
                else if let current = freeRatio, abs(current - ratio) < 0.000001 { freeRatio = nil }
            }
        default: break
        }
        // Mirroring is applied after rotation in the render graph.
        if flipped { turns = (turns + 2) % 4 }
    }

    mutating func flipHorizontally() {
        flipped.toggle()
        horizontalPerspective = -horizontalPerspective
        x = 1 - x
        if straighten != 0 { straighten = -straighten }
    }
}

extension PhotoEditCrop {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        aspect = try values.decode(PhotoCropAspect.self, forKey: .aspect)
        turns = try values.decode(Int.self, forKey: .turns)
        zoom = try values.decode(Double.self, forKey: .zoom)
        x = try values.decode(Double.self, forKey: .x)
        y = try values.decode(Double.self, forKey: .y)
        freeRatio = try values.decodeIfPresent(CGFloat.self, forKey: .freeRatio)
        flipped = try values.decodeIfPresent(Bool.self, forKey: .flipped) ?? false
        disabledAxes = try values.decodeIfPresent(Set<PhotoCropAxis>.self, forKey: .disabledAxes) ?? []
        verticalPerspective = try values.decodeIfPresent(Double.self, forKey: .verticalPerspective) ?? 0
        horizontalPerspective = try values.decodeIfPresent(Double.self, forKey: .horizontalPerspective) ?? 0
        straighten = try values.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
    }
}

/// The editor works in top-left image pixels. Only the renderer converts to Core Image coordinates.
enum PhotoCropCorner: CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var left: Bool { self == .topLeft || self == .bottomLeft }
    var top: Bool { self == .topLeft || self == .topRight }

    func point(in rect: CGRect) -> CGPoint {
        CGPoint(x: left ? rect.minX : rect.maxX, y: top ? rect.minY : rect.maxY)
    }
}

extension PhotoEditCrop {
    // At 4× zoom at least one side must still span a quarter of the source.
    // Stop along the finger's path before encoding the new aspect and zoom.
    private func limitedFreeformSize(_ proposed: CGSize, from start: CGSize, in size: CGSize) -> CGSize {
        let minimum = CGSize(width: size.width / 4, height: size.height / 4)
        guard proposed.width < minimum.width, proposed.height < minimum.height else { return proposed }
        func travel(_ before: CGFloat, _ after: CGFloat, limit: CGFloat) -> CGFloat {
            guard before >= limit, before > after else { return 0 }
            return (before - limit) / (before - after)
        }
        let fraction = max(travel(start.width, proposed.width, limit: minimum.width),
                           travel(start.height, proposed.height, limit: minimum.height))
        return CGSize(width: start.width + fraction * (proposed.width - start.width),
                      height: start.height + fraction * (proposed.height - start.height))
    }

    func resizing(_ corner: PhotoCropCorner, translation: CGSize, in size: CGSize) -> Self {
        let frame = selection(in: size)
        let anchor = CGPoint(x: corner.left ? frame.maxX : frame.minX, y: corner.top ? frame.maxY : frame.minY)
        let maxW = corner.left ? anchor.x : size.width - anchor.x
        let maxH = corner.top ? anchor.y : size.height - anchor.y
        let proposedW = frame.width + (corner.left ? -1 : 1) * translation.width
        let proposedH = frame.height + (corner.top ? -1 : 1) * translation.height
        let w: CGFloat, h: CGFloat
        if aspect == .freeform {
            let proposed = CGSize(width: min(maxW, max(min(frame.width, size.width / 16), proposedW)),
                                  height: min(maxH, max(min(frame.height, size.height / 16), proposedH)))
            let limited = limitedFreeformSize(proposed, from: frame.size, in: size)
            (w, h) = (limited.width, limited.height)
        } else {
            let ratio = frame.width / frame.height
            // Project the finger onto the locked diagonal, preserving the opposite corner.
            let width = (proposedW * ratio + proposedH) / (ratio + 1 / ratio)
            w = min(maxW, maxH * ratio, max(min(size.width, size.height * ratio) / 4, width))
            h = w / ratio
        }
        guard w > 0, h > 0 else { return self }
        var next = self
        let ratio = w / h
        if aspect == .freeform { next.freeRatio = ratio }
        next.zoom = min(4, max(1, min(size.width, size.height * ratio) / w))
        let actual = next.selection(in: size)
        next.position(left: corner.left ? anchor.x - actual.width : anchor.x,
                      top: corner.top ? anchor.y - actual.height : anchor.y, in: size)
        return next
    }

    func resizing(_ edge: PhotoCropEdge, by delta: CGFloat, in size: CGSize) -> Self {
        let frame = selection(in: size)
        guard !frame.isEmpty else { return self }
        let horizontal = edge == .left || edge == .right
        let leading = edge == .left || edge == .top
        let length = horizontal ? frame.width : frame.height
        let extent = horizontal ? size.width : size.height
        let fixed = horizontal ? (leading ? frame.maxX : frame.minX) : (leading ? frame.maxY : frame.minY)
        let capacity = leading ? fixed : extent - fixed
        let proposed = length + (leading ? -delta : delta)
        let ratio = frame.width / frame.height
        let fitted = horizontal ? min(size.width, size.height * ratio) : min(size.height, size.width / ratio)
        let nextLength = min(capacity, aspect == .freeform ? extent : fitted,
                             max(aspect == .freeform ? min(length, extent / 16) : fitted / 4, proposed))
        guard nextLength > 0 else { return self }
        let w = horizontal ? nextLength : (aspect == .freeform ? frame.width : nextLength * ratio)
        let h = horizontal ? (aspect == .freeform ? frame.height : nextLength / ratio) : nextLength
        var next = self
        var target = CGSize(width: w, height: h)
        if aspect == .freeform {
            target = limitedFreeformSize(target, from: frame.size, in: size)
            next.freeRatio = target.width / target.height
        }
        next.zoom = min(4, max(1, min(size.width / target.width, size.height / target.height)))
        let actual = next.selection(in: size)
        next.position(left: horizontal ? (leading ? fixed - actual.width : fixed) : frame.midX - actual.width / 2,
                      top: horizontal ? frame.midY - actual.height / 2 : (leading ? fixed - actual.height : fixed), in: size)
        return next
    }

    mutating func position(left: CGFloat, top: CGFloat, in size: CGSize) {
        let frame = selection(in: size)
        let dx = size.width - frame.width, dy = size.height - frame.height
        x = dx > 0.000001 ? min(1, max(0, left / dx)) : 0.5
        y = dy > 0.000001 ? min(1, max(0, top / dy)) : 0.5
    }
}

enum PhotoCropEdge: CaseIterable { case top, bottom, left, right }
