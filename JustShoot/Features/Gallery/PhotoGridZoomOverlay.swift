import UIKit

enum PhotoGridZoomTiming {
    fileprivate static let tapBlendEnd: CGFloat = 0.9

    static func tapMovement(at time: CGFloat) -> CGFloat {
        // Reach the final width before fading the exposed edges of the old grid.
        let progress = min(1, time / tapBlendEnd)
        return easedFraction(progress + 0.25 * progress * (1 - progress))
    }

    fileprivate static func easedFraction(_ value: CGFloat, from start: CGFloat = 0, to end: CGFloat = 1) -> CGFloat {
        let fraction = min(1, max(0, (value - start) / (end - start)))
        return fraction * fraction * (3 - 2 * fraction)
    }
}

/// Each arrangement scales around the viewport's horizontal center and
/// follows the focal photo vertically.
struct PhotoGridZoomFrame {
    let geometry: PhotoGridGeometry
    let scale: CGFloat
    let origin: CGPoint

    init(geometry: PhotoGridGeometry, side: CGFloat, anchor: SquareGridLayout.Anchor,
         viewport: CGRect, insets: UIEdgeInsets, followsHorizontalFocus: Bool = false) {
        self.geometry = geometry
        scale = side / geometry.side
        let focal = anchor.point(in: geometry.frame(for: anchor.indexPath.item))
        let width = geometry.width * scale
        let x: CGFloat
        if followsHorizontalFocus {
            let oppositeEdge = viewport.maxX - width
            x = min(max(viewport.minX, oppositeEdge),
                    max(min(viewport.minX, oppositeEdge), anchor.viewportPoint.x - focal.x * scale))
        } else {
            x = viewport.midX - width / 2
        }
        let top = -geometry.topInset(for: insets.top)
        let bottom = max(top, geometry.height * scale + insets.bottom - viewport.height)
        let offset = min(max(focal.y * scale - anchor.viewportPoint.y, top), bottom)
        origin = CGPoint(x: x, y: -offset)
    }

    var transform: CGAffineTransform {
        CGAffineTransform(translationX: origin.x, y: origin.y).scaledBy(x: scale, y: scale)
    }

    func localRect(for viewport: CGRect) -> CGRect {
        let outset = geometry.alignsTileEdges ? 0.5 / geometry.displayScale : 0
        return CGRect(
            x: (viewport.minX - outset - origin.x) / scale,
            y: (viewport.minY - outset - origin.y) / scale,
            width: (viewport.width + 2 * outset) / scale,
            height: (viewport.height + 2 * outset) / scale
        )
    }

    func items(in viewport: CGRect) -> [Int] {
        guard geometry.count > 0, scale > 0, !viewport.isEmpty else { return [] }
        let local = localRect(for: viewport)
        let rows = geometry.rows(intersecting: local)
        guard !rows.isEmpty else { return [] }
        let columns = geometry.columns
        let pitch = geometry.pitch
        let margin = PhotoGridGeometry.margin
        let firstCol = max(0, Int(floor((local.minX - margin) / pitch)))
        let endCol = min(columns, max(firstCol, Int(ceil((local.maxX - margin) / pitch))))
        guard firstCol < endCol else { return [] }

        var result: [Int] = []
        result.reserveCapacity(rows.count * (endCol - firstCol))
        let leading = geometry.leadingSlots
        let count = geometry.count
        let aligns = geometry.alignsTileEdges

        for row in rows {
            let rowBase = row * columns - leading
            let startItem = max(0, rowBase + firstCol)
            let stopItem = min(count, rowBase + endCol)
            guard startItem < stopItem else { continue }
            for item in startItem..<stopItem {
                if aligns {
                    if tileFrame(for: item).intersects(viewport) { result.append(item) }
                } else {
                    if geometry.frame(for: item).intersects(local) { result.append(item) }
                }
            }
        }
        return result
    }

    func tileFrame(for item: Int) -> CGRect {
        geometry.frame(at: geometry.slot(for: item), scale: scale, origin: origin)
    }
}

/// Blend the adjacent resting arrangements, including the wider steps
/// into the overview. Both are scaled to the size reported by the gesture.
struct PhotoGridZoomPresentation {
    let sparse: PhotoGridZoomFrame
    let dense: PhotoGridZoomFrame
    let progress: CGFloat

    init(grid: PhotoGridGeometry, side: CGFloat, anchor: SquareGridLayout.Anchor, leadingSlots: [Int: Int],
         viewport: CGRect, insets: UIEdgeInsets) {
        var larger: PhotoGridGeometry?
        var smaller: PhotoGridGeometry?
        for columns in SquareGridLayout.zoomStops {
            let geometry = PhotoGridGeometry(width: grid.width, columns: columns, count: grid.count,
                leadingSlots: leadingSlots[columns, default: 0], displayScale: grid.displayScale)
            if abs(geometry.side - side) < 0.00001 {
                larger = geometry
                smaller = geometry
                break
            }
            if geometry.side > side && geometry.side < (larger?.side ?? .infinity) { larger = geometry }
            if geometry.side < side && geometry.side > (smaller?.side ?? 0) { smaller = geometry }
        }
        let lower = larger ?? smaller ?? grid
        let upper = smaller ?? lower
        sparse = PhotoGridZoomFrame(geometry: lower, side: side, anchor: anchor, viewport: viewport, insets: insets)
        if lower.columns == upper.columns {
            dense = sparse
            progress = 0
        } else {
            dense = PhotoGridZoomFrame(geometry: upper, side: side, anchor: anchor, viewport: viewport, insets: insets)
            let position = (lower.side - side) / (lower.side - upper.side)
            // Ease in and out across most of the step, with short stable
            // ranges on either side of the resting density.
            progress = PhotoGridZoomTiming.easedFraction(position, from: 0.12, to: 0.88)
        }
    }
}

/// Draws zero-backing-store solid color gutter bars in local grid coordinates,
/// eliminating full-screen `CAShapeLayer` masks and GPU offscreen render passes.
private final class PhotoGridGutterLayer: CALayer {
    private static func makeDisabledActions() -> [String: any CAAction] {
        [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "transform": NSNull(),
            "backgroundColor": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull()
        ]
    }

    private var bars: [CALayer] = []
    private var lastColumns = 0
    private var lastCount = 0
    private var lastLeading = 0
    private var lastRows: Range<Int> = 0..<0
    private var lastWidth: CGFloat = 0
    private var lastColor: CGColor?

    override init() {
        super.init()
        anchorPoint = .zero
        allowsEdgeAntialiasing = false
        actions = Self.makeDisabledActions()
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(geometry: PhotoGridGeometry, rows: Range<Int>, color: CGColor) {
        guard geometry.spacing > 0, geometry.count > 0, !rows.isEmpty else {
            isHidden = true
            return
        }
        isHidden = false
        let totalRows = (geometry.count + geometry.leadingSlots + geometry.columns - 1) / geometry.columns
        let clampedRows = max(0, rows.lowerBound)..<min(totalRows, rows.upperBound)
        guard !clampedRows.isEmpty else {
            isHidden = true
            return
        }
        if lastColumns == geometry.columns,
           lastCount == geometry.count,
           lastLeading == geometry.leadingSlots,
           lastRows == clampedRows,
           lastWidth == geometry.width {
            if lastColor != color {
                lastColor = color
                for bar in bars where !bar.isHidden { bar.backgroundColor = color }
            }
            return
        }
        lastColumns = geometry.columns
        lastCount = geometry.count
        lastLeading = geometry.leadingSlots
        lastRows = clampedRows
        lastWidth = geometry.width
        lastColor = color

        let columns = geometry.columns
        let pitch = geometry.pitch
        let side = geometry.side
        let spacing = geometry.spacing
        let margin = PhotoGridGeometry.margin
        let top = PhotoGridGeometry.top
        let leading = geometry.leadingSlots
        let count = geometry.count
        let lastItemPos = count + leading - 1
        let lastRow = totalRows - 1
        let lastRowMaxCol = lastItemPos % columns

        var used = 0
        func placeBar(_ frame: CGRect) {
            guard frame.width > 0, frame.height > 0 else { return }
            let bar: CALayer
            if used < bars.count {
                bar = bars[used]
            } else {
                bar = CALayer()
                bar.anchorPoint = .zero
                bar.allowsEdgeAntialiasing = false
                bar.actions = Self.makeDisabledActions()
                addSublayer(bar)
                bars.append(bar)
            }
            bar.isHidden = false
            bar.backgroundColor = color
            bar.frame = frame
            used += 1
        }

        // Vertical gutters between adjacent columns (0, 2, or 4 bars for 1/3/5 columns).
        if columns > 1 {
            for col in 0..<(columns - 1) {
                let minRow = (col < leading) ? max(clampedRows.lowerBound, 1) : clampedRows.lowerBound
                let maxRowExclusive = (col >= lastRowMaxCol) ? min(clampedRows.upperBound, lastRow) : clampedRows.upperBound
                guard minRow < maxRowExclusive else { continue }
                let x = margin + CGFloat(col) * pitch + side
                let y = top + CGFloat(minRow) * pitch
                let maxY = top + CGFloat(maxRowExclusive - 1) * pitch + side
                placeBar(CGRect(x: x, y: y, width: spacing, height: maxY - y))
            }
        }

        // Horizontal gutters between consecutive rows (at most ~14 bars on screen).
        let lastGapRow = min(lastRow, clampedRows.upperBound)
        if clampedRows.lowerBound < lastGapRow {
            for row in clampedRows.lowerBound..<lastGapRow {
                let spanStart = (row == 0) ? min(columns, leading) : 0
                let spanEnd = (row + 1 == lastRow) ? (lastRowMaxCol + 1) : columns
                guard spanStart < spanEnd else { continue }
                let x = margin + CGFloat(spanStart) * pitch
                let maxX = margin + CGFloat(spanEnd - 1) * pitch + side
                let y = top + CGFloat(row) * pitch + side
                placeBar(CGRect(x: x, y: y, width: maxX - x, height: spacing))
            }
        }

        while used < bars.count {
            bars[used].isHidden = true
            used += 1
        }
    }
}

final class PhotoGridZoomOverlay: UIView {
    struct PhotoContent {
        let photo: Photo
        let isSelected: Bool
    }

    struct FastLookup {
        let assetIDAt: (Int) -> String?
        let photoIDAt: (Int) -> UUID?
        let isSelectedAt: (Int) -> Bool
        let hasSelection: Bool
    }

    @MainActor
    private final class BrowsingLayer {
        let view = UIView()
        let gutters = PhotoGridGutterLayer()
        var items: [Int] = []
        var tiles: [Int: PhotoGridThumbnailView] = [:]

        init() {
            view.layer.anchorPoint = .zero
            view.layer.allowsGroupOpacity = false
            view.layer.addSublayer(gutters)
        }
    }

    @MainActor
    private enum ArrangementLayer {
        case browsing(BrowsingLayer)
        case overview(PhotoGridBandCanvas)

        var rootView: UIView {
            switch self {
            case let .browsing(layer): layer.view
            case let .overview(canvas): canvas
            }
        }
    }

    private struct ThumbnailRequest {
        let token: UUID
        let task: Task<Void, Never>
    }

    private let grid: PhotoGridGeometry
    private let isEditing: Bool
    private let insets: UIEdgeInsets
    private let source: (Int) -> PhotoContent?
    private let fastLookup: FastLookup?
    private let basePixels: Int
    private var previewPixels: Int
    private let baseImages: [Int: UIImage]
    private var initialBands: [Int: PhotoGridBandTransfer]
    private let initialBackdrop: UIImage?
    private let canvas = UIView()
    private let underlay = UIView()
    private let backdrop = UIImageView()
    private let backdropClip = UIView()
    private let backdropGutters = PhotoGridGutterLayer()
    private let backdropLeadingCover = PhotoGridZoomOverlay.makeSolidCoverLayer()
    private let backdropTrailingCover = PhotoGridZoomOverlay.makeSolidCoverLayer()
    private let backdropLowerLeftCover = PhotoGridZoomOverlay.makeSolidCoverLayer()
    private let backdropLowerRightCover = PhotoGridZoomOverlay.makeSolidCoverLayer()
    private lazy var backdropImage: UIImage? = initialBackdrop
        ?? Self.renderBackdrop(from: baseImages, grid: grid, viewport: frame)
    private var tapTopEffect: (view: UIVisualEffectView, mask: CAGradientLayer)?
    private var grids: [Int: ArrangementLayer] = [:]
    private var spareTiles: [PhotoGridThumbnailView] = []
    private var contents: [Int: PhotoContent] = [:]
    private var images: [Int: UIImage] = [:]
    private var inFlight: [Int: ThumbnailRequest] = [:]
    private var attempted: Set<Int> = []
    private var visibleBrowsing: Set<Int> = []
    private var pending: ArraySlice<Int> = []
    private var prewarmedColumns: Set<Int> = []
    private static let maxRequests = 8
    private static let maxSpareTiles = 96
    private static let maxCachedBrowsingImages = 240

    init(frame: CGRect, grid: PhotoGridGeometry, editing: Bool, insets: UIEdgeInsets, basePixels: Int,
         baseImages: [Int: UIImage], initialBands: [Int: PhotoGridBandTransfer] = [:],
         initialBackdrop: UIImage? = nil, fastLookup: FastLookup? = nil,
         source: @escaping (Int) -> PhotoContent?) {
        self.grid = grid
        isEditing = editing
        self.insets = insets
        self.basePixels = basePixels
        previewPixels = min(basePixels, 320)
        self.baseImages = baseImages
        self.initialBands = initialBands
        self.initialBackdrop = initialBackdrop
        self.fastLookup = fastLookup
        self.source = source
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true

        let margin = PhotoGridGeometry.margin
        canvas.frame = CGRect(x: insets.left + margin, y: 0,
                              width: max(0, grid.width - 2 * margin), height: bounds.height)
        canvas.bounds = canvas.frame
        canvas.clipsToBounds = true
        addSubview(canvas)
        underlay.frame = canvas.bounds
        underlay.bounds = canvas.bounds
        canvas.addSubview(underlay)
        backdrop.frame = canvas.bounds
        backdrop.backgroundColor = .secondarySystemBackground
        backdropClip.clipsToBounds = true
        backdropClip.addSubview(backdrop)
        backdropClip.layer.addSublayer(backdropGutters)
        backdropClip.layer.addSublayer(backdropLeadingCover)
        backdropClip.layer.addSublayer(backdropTrailingCover)
        backdropClip.layer.addSublayer(backdropLowerLeftCover)
        backdropClip.layer.addSublayer(backdropLowerRightCover)
        underlay.addSubview(backdropClip)
    }

    private static func makeSolidCoverLayer() -> CALayer {
        let cover = CALayer()
        cover.anchorPoint = .zero
        cover.allowsEdgeAntialiasing = false
        cover.isHidden = true
        cover.actions = [
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "backgroundColor": NSNull(),
            "hidden": NSNull()
        ]
        return cover
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var resolvedPageColor: CGColor {
        let color: UIColor
        if let bg = backgroundColor, bg.cgColor.alpha >= 0.99 {
            color = bg
        } else if let superBg = superview?.backgroundColor, superBg.cgColor.alpha >= 0.99 {
            color = superBg
        } else {
            color = .systemBackground
        }
        return color.resolvedColor(with: traitCollection).cgColor
    }

    private func makeBandSource() -> PhotoGridBandSource {
        let hasSelection = fastLookup?.hasSelection ?? isEditing
        return PhotoGridBandSource(
            assetIDAt: { [weak self] item in
                guard let self else { return nil }
                if let fastLookup { return fastLookup.assetIDAt(item) }
                return self.content(at: item)?.photo.assetLocalIdentifier
            },
            photoIDAt: { [weak self] item in
                guard let self else { return nil }
                if let fastLookup { return fastLookup.photoIDAt(item) }
                return self.content(at: item)?.photo.id
            },
            photoAt: { [weak self] item in
                self?.content(at: item)?.photo
            },
            isSelectedAt: { [weak self] item in
                guard let self, self.isEditing else { return false }
                if let fastLookup { return fastLookup.isSelectedAt(item) }
                return self.content(at: item)?.isSelected ?? false
            },
            overrideImageAt: { [weak self] item in
                guard let self else { return nil }
                return self.baseImages[item] ?? self.images[item]
            },
            isEditing: isEditing,
            hasSelection: hasSelection
        )
    }

    private func content(at item: Int) -> PhotoContent? {
        if let cached = contents[item] { return cached }
        let fetched = source(item)
        if let fetched { contents[item] = fetched }
        return fetched
    }

    private static func renderBackdrop(from images: [Int: UIImage], grid: PhotoGridGeometry,
                                       viewport: CGRect) -> UIImage? {
        guard !images.isEmpty, !viewport.isEmpty else { return nil }
        // Keep the old screen's color and texture behind cold rows. Bound the
        // number of draws by grouping the ready tiles into at most 5 × 6 regions.
        let rows = grid.rows(intersecting: viewport)
        let rowStep = max(1, (rows.count + 5) / 6)
        let columnStep = max(1, (grid.columns + 4) / 5)
        var samples: [PhotoGridGeometry.Slot: UIImage] = [:]
        samples.reserveCapacity(30)
        var fill: UIImage?
        for (item, image) in images {
            if fill == nil { fill = image }
            let slot = grid.slot(for: item)
            guard rows.contains(slot.row) else { continue }
            let sample = PhotoGridGeometry.Slot(row: (slot.row - rows.lowerBound) / rowStep,
                                               column: slot.column / columnStep)
            if samples[sample] == nil {
                samples[sample] = image
                if samples.count >= 30 { break }
            }
        }
        guard let fill else { return nil }
        let size = CGSize(width: 32, height: 64)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .low
            context.cgContext.setFillColor(UIColor.secondarySystemBackground.cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: size))
            fill.draw(in: CGRect(origin: .zero, size: size))
            for (sample, image) in samples {
                let first = PhotoGridGeometry.Slot(row: rows.lowerBound + sample.row * rowStep,
                                                   column: sample.column * columnStep)
                let origin = grid.frame(at: first).origin
                let rect = CGRect(x: (origin.x - viewport.minX) * size.width / viewport.width,
                                  y: (origin.y - viewport.minY) * size.height / viewport.height,
                                  width: CGFloat(columnStep) * grid.pitch * size.width / viewport.width,
                                  height: CGFloat(rowStep) * grid.pitch * size.height / viewport.height)
                image.draw(in: rect)
            }
            context.cgContext.setBlendMode(.normal)
            context.cgContext.setFillColor(UIColor.secondarySystemBackground.withAlphaComponent(0.18).cgColor)
            context.cgContext.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// Asynchronously pre-renders adjacent overview density bands before the user crosses into them.
    func prewarmAdjacentOverview(around columns: Int, anchor: SquareGridLayout.Anchor,
                                 leadingSlots: [Int: Int]) {
        let stops = SquareGridLayout.zoomStops
        guard let index = stops.firstIndex(of: columns) else { return }
        var candidates: [Int] = []
        if index + 1 < stops.count { candidates.append(stops[index + 1]) }
        if index - 1 >= 0 { candidates.append(stops[index - 1]) }
        for stop in candidates where SquareGridLayout.coversHeader(columns: stop) && !prewarmedColumns.contains(stop) {
            prewarmedColumns.insert(stop)
            let targetGeometry = PhotoGridGeometry(width: grid.width, columns: stop, count: grid.count,
                leadingSlots: leadingSlots[stop, default: 0], displayScale: grid.displayScale)
            let targetFrame = PhotoGridZoomFrame(geometry: targetGeometry, side: targetGeometry.side,
                anchor: anchor, viewport: canvas.bounds, insets: insets)
            let bandCanvas = ensureOverviewCanvas(for: targetGeometry)
            bandCanvas.prewarm(viewport: canvas.bounds, scale: targetFrame.scale, origin: targetFrame.origin)
        }
    }

    func show(side: CGFloat, anchor: SquareGridLayout.Anchor, leadingSlots: [Int: Int]) {
        let presentation = PhotoGridZoomPresentation(grid: grid, side: side, anchor: anchor,
            leadingSlots: leadingSlots, viewport: canvas.bounds, insets: insets)
        let showsSparse = presentation.sparse.geometry.columns != presentation.dense.geometry.columns
            && presentation.progress < 1
        previewPixels = PhotoGridView.thumbnailPixels(for: min(side, presentation.dense.geometry.side),
            displayScale: traitCollection.displayScale)
        previewPixels = min(basePixels, 320, previewPixels)
        paint(back: presentation.dense, front: showsSparse ? presentation.sparse : nil,
              backOpacity: 1, frontOpacity: 1 - presentation.progress, showsBackdrop: true)
        let topY = showsSparse
            ? presentation.sparse.origin.y + (presentation.dense.origin.y - presentation.sparse.origin.y) * presentation.progress
            : presentation.dense.origin.y
        updateTapTopEffect(top: topY)
        if presentation.progress > 0.35 {
            prewarmAdjacentOverview(around: presentation.dense.geometry.columns, anchor: anchor,
                                    leadingSlots: leadingSlots)
        }
    }

    func showTap(side: CGFloat, anchor: SquareGridLayout.Anchor, target: PhotoGridGeometry, time: CGFloat) {
        // A tap has a known destination. Prepare that grid once and let it
        // take over as the original tiles approach their new size.
        let outgoing = PhotoGridZoomFrame(geometry: grid, side: side, anchor: anchor,
            viewport: canvas.bounds, insets: insets, followsHorizontalFocus: true)
        // Both arrangements use the same apparent tile size throughout the dissolve.
        let incoming = PhotoGridZoomFrame(geometry: target, side: side, anchor: anchor,
            viewport: canvas.bounds, insets: insets)
        // Run the dissolve on elapsed time so it does not inherit the
        // acceleration of the tile motion in the middle of the tap.
        let blend = PhotoGridZoomTiming.easedFraction(time, from: 0.32, to: PhotoGridZoomTiming.tapBlendEnd)
        // Leave the original grid fully painted beneath the blend. Retire its
        // edges only after the destination is opaque.
        let outgoingOpacity = 1 - PhotoGridZoomTiming.easedFraction(time, from: PhotoGridZoomTiming.tapBlendEnd)
        paint(back: outgoing, front: incoming, backOpacity: outgoingOpacity,
              frontOpacity: blend, showsBackdrop: false)
        updateTapTopEffect(top: outgoing.origin.y + (incoming.origin.y - outgoing.origin.y) * blend)
    }

    /// Apparent width of one tile in `canvas` coordinates for the mounted arrangement, used in tests.
    func presentedTileWidth(forColumns columns: Int) -> CGFloat? {
        guard let arrangement = grids[columns] else { return nil }
        switch arrangement {
        case let .browsing(layer):
            guard let tile = layer.view.subviews.first else { return nil }
            return tile.convert(tile.bounds, to: canvas).width
        case let .overview(bandCanvas):
            guard let band = bandCanvas.layer.sublayers?.first else { return nil }
            return band.frame.width / CGFloat(columns)
        }
    }

    func exportBandTransfer(for columns: Int) -> PhotoGridBandTransfer? {
        guard case let .overview(bandCanvas) = grids[columns] else { return nil }
        return bandCanvas.exportTransfer()
    }

    private func updateTapTopEffect(top: CGFloat) {
        // UIKit starts shading this edge when the real grid scrolls. Keep the
        // title readable if zooming moves pictures under it before that handoff.
        guard insets.top > 0, frame.minY <= -insets.top + 1 else { return }
        let coverage = PhotoGridZoomTiming.easedFraction(insets.top - top, to: 32)
        guard coverage > 0 else {
            tapTopEffect?.view.isHidden = true
            return
        }
        let effect: (view: UIVisualEffectView, mask: CAGradientLayer)
        if let current = tapTopEffect {
            effect = current
        } else {
            let view = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
            view.frame = CGRect(x: canvas.frame.minX, y: 0, width: canvas.frame.width, height: insets.top + 12)
            let mask = CAGradientLayer()
            mask.frame = view.bounds
            mask.locations = [0, 0.65, 1]
            mask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
            view.layer.mask = mask
            addSubview(view)
            effect = (view, mask)
            tapTopEffect = effect
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effect.view.isHidden = false
        effect.mask.opacity = Float(coverage)
        CATransaction.commit()
    }

    private func paint(back: PhotoGridZoomFrame, front: PhotoGridZoomFrame?, backOpacity: CGFloat,
                       frontOpacity: CGFloat, showsBackdrop: Bool) {
        let pageColor = resolvedPageColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Keep previously built arrangements warm in `grids` across direction reversals,
        // detaching their root view so only the 1–2 active arrangements stay in the layer tree.
        let backColumns = back.geometry.columns
        let frontColumns = front?.geometry.columns
        var detachedAnyBrowsing = false
        for (columns, arrangement) in grids where columns != backColumns && columns != frontColumns {
            let root = arrangement.rootView
            if root.superview != nil {
                root.removeFromSuperview()
                if case .browsing = arrangement { detachedAnyBrowsing = true }
            }
            if case let .overview(bandCanvas) = arrangement {
                bandCanvas.setFetchingEnabled(false, retainCachedBands: true)
            }
        }

        let backChanged = display(back, opacity: backOpacity, inFront: false, pageColor: pageColor)
        let frontChanged = front.map { display($0, opacity: frontOpacity, inFront: true, pageColor: pageColor) } ?? false

        let backNeedsBackdrop = showsBackdrop && hasMissingVisibleTiles(for: back)
        let frontNeedsBackdrop = showsBackdrop && frontOpacity > 0 && front.map(hasMissingVisibleTiles(for:)) == true
        let showBackdropNow = backNeedsBackdrop || frontNeedsBackdrop
        backdropClip.isHidden = !showBackdropNow
        if showBackdropNow {
            if backdrop.image == nil { backdrop.image = backdropImage }
            let backRect = CGRect(
                x: back.origin.x,
                y: back.origin.y,
                width: back.geometry.width * back.scale,
                height: back.geometry.height * back.scale
            )
            let coverage: CGRect
            let frontRect: CGRect?
            if frontNeedsBackdrop, let front {
                let rect = CGRect(
                    x: front.origin.x,
                    y: front.origin.y,
                    width: front.geometry.width * front.scale,
                    height: front.geometry.height * front.scale
                )
                frontRect = rect
                coverage = backNeedsBackdrop ? backRect.union(rect) : rect
            } else {
                frontRect = nil
                coverage = backRect
            }
            let visibleBackdrop = canvas.bounds.intersection(coverage)
            backdropClip.frame = visibleBackdrop.isNull ? .zero : visibleBackdrop
            backdropClip.bounds = backdropClip.frame
            let maskSource = backNeedsBackdrop ? back : (front ?? back)
            updateBackdropGutters(geometry: maskSource.geometry, scale: maskSource.scale,
                                  origin: maskSource.origin, color: pageColor)
            let frontExtendsBelow = backNeedsBackdrop && (frontRect.map { $0.maxY > backRect.maxY } ?? false)
            updateBackdropEmptySlotCovers(geometry: maskSource.geometry, scale: maskSource.scale,
                                          origin: maskSource.origin, color: pageColor,
                                          coverToBottom: !frontExtendsBelow)
            updateBackdropLowerWingCovers(backBottom: backRect.maxY, frontRect: backNeedsBackdrop ? frontRect : nil,
                                          color: pageColor)
        }
        CATransaction.commit()

        guard backChanged || frontChanged || detachedAnyBrowsing else { return }
        refreshBrowsingRequests(back: back, front: front)
    }

    private func updateBackdropGutters(geometry: PhotoGridGeometry, scale: CGFloat,
                                       origin: CGPoint, color: CGColor) {
        guard geometry.spacing > 0, !backdropClip.bounds.isEmpty, scale > 0 else {
            backdropGutters.isHidden = true
            return
        }
        let local = CGRect(
            x: (backdropClip.bounds.minX - origin.x) / scale,
            y: (backdropClip.bounds.minY - origin.y) / scale,
            width: backdropClip.bounds.width / scale,
            height: backdropClip.bounds.height / scale
        )
        backdropGutters.position = origin
        backdropGutters.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
        backdropGutters.update(geometry: geometry, rows: geometry.rows(intersecting: local), color: color)
    }

    private func updateBackdropEmptySlotCovers(geometry: PhotoGridGeometry, scale: CGFloat,
                                               origin: CGPoint, color: CGColor, coverToBottom: Bool) {
        let clipBounds = backdropClip.bounds
        guard geometry.count > 0, !clipBounds.isEmpty, scale > 0 else {
            backdropLeadingCover.isHidden = true
            backdropTrailingCover.isHidden = true
            return
        }

        if geometry.leadingSlots > 0 {
            let firstTile = geometry.frame(at: geometry.slot(for: 0), scale: scale, origin: origin)
            let rect = CGRect(x: clipBounds.minX, y: firstTile.minY,
                              width: max(0, firstTile.minX - clipBounds.minX),
                              height: firstTile.height).intersection(clipBounds)
            if !rect.isNull && !rect.isEmpty {
                backdropLeadingCover.isHidden = false
                backdropLeadingCover.backgroundColor = color
                backdropLeadingCover.frame = rect
            } else {
                backdropLeadingCover.isHidden = true
            }
        } else {
            backdropLeadingCover.isHidden = true
        }

        let lastSlot = geometry.slot(for: geometry.count - 1)
        if lastSlot.column < geometry.columns - 1 {
            let lastTile = geometry.frame(at: lastSlot, scale: scale, origin: origin)
            let maxY = coverToBottom ? max(lastTile.maxY, clipBounds.maxY) : lastTile.maxY
            let rect = CGRect(x: lastTile.maxX, y: lastTile.minY,
                              width: max(0, clipBounds.maxX - lastTile.maxX),
                              height: max(0, maxY - lastTile.minY)).intersection(clipBounds)
            if !rect.isNull && !rect.isEmpty {
                backdropTrailingCover.isHidden = false
                backdropTrailingCover.backgroundColor = color
                backdropTrailingCover.frame = rect
            } else {
                backdropTrailingCover.isHidden = true
            }
        } else {
            backdropTrailingCover.isHidden = true
        }
    }

    private func hasMissingVisibleTiles(for frame: PhotoGridZoomFrame) -> Bool {
        guard let arrangement = grids[frame.geometry.columns] else { return true }
        switch arrangement {
        case let .overview(bandCanvas):
            return bandCanvas.hasMissingVisibleThumbnails()
        case let .browsing(layer):
            return layer.items.contains { layer.tiles[$0]?.image == nil }
        }
    }

    func thumbnail(at item: Int) -> UIImage? {
        if let image = baseImages[item] ?? images[item] { return image }
        for arrangement in grids.values {
            if case let .overview(bandCanvas) = arrangement, let image = bandCanvas.thumbnail(at: item) {
                return image
            }
        }
        return nil
    }

    /// Leave the same backing under the live cells through a cold layout handoff.
    func detachBackdrop(in viewport: CGRect, geometry: PhotoGridGeometry, insets: UIEdgeInsets) -> UIView? {
        let originX = viewport.minX + insets.left + PhotoGridGeometry.margin
        let width = max(0, geometry.width - 2 * PhotoGridGeometry.margin)
        let visible = viewport.intersection(CGRect(x: originX, y: 0, width: width, height: geometry.height))
        guard !visible.isEmpty else { return nil }
        let pageColor = resolvedPageColor
        backdropClip.removeFromSuperview()
        backdropClip.isHidden = false
        if backdrop.image == nil { backdrop.image = backdropImage }
        backdropClip.frame = visible
        backdropClip.bounds = visible.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
        backdrop.frame = CGRect(x: originX - viewport.minX, y: 0, width: width, height: viewport.height)
        let origin = CGPoint(x: originX - viewport.minX, y: -viewport.minY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updateBackdropGutters(geometry: geometry, scale: 1, origin: origin, color: pageColor)
        updateBackdropEmptySlotCovers(geometry: geometry, scale: 1, origin: origin,
                                      color: pageColor, coverToBottom: true)
        backdropLowerLeftCover.isHidden = true
        backdropLowerRightCover.isHidden = true
        CATransaction.commit()
        return backdropClip
    }

    private func updateBackdropLowerWingCovers(backBottom: CGFloat, frontRect: CGRect?, color: CGColor) {
        let clipBounds = backdropClip.bounds
        guard let frontRect, !clipBounds.isEmpty, frontRect.maxY > backBottom else {
            backdropLowerLeftCover.isHidden = true
            backdropLowerRightCover.isHidden = true
            return
        }
        let wingY = max(clipBounds.minY, backBottom)
        let wingH = max(0, clipBounds.maxY - wingY)
        guard wingH > 0 else {
            backdropLowerLeftCover.isHidden = true
            backdropLowerRightCover.isHidden = true
            return
        }
        let leftW = max(0, frontRect.minX - clipBounds.minX)
        if leftW > 0 {
            backdropLowerLeftCover.isHidden = false
            backdropLowerLeftCover.backgroundColor = color
            backdropLowerLeftCover.frame = CGRect(x: clipBounds.minX, y: wingY, width: leftW, height: wingH)
        } else {
            backdropLowerLeftCover.isHidden = true
        }
        let rightW = max(0, clipBounds.maxX - frontRect.maxX)
        if rightW > 0 {
            backdropLowerRightCover.isHidden = false
            backdropLowerRightCover.backgroundColor = color
            backdropLowerRightCover.frame = CGRect(x: frontRect.maxX, y: wingY, width: rightW, height: wingH)
        } else {
            backdropLowerRightCover.isHidden = true
        }
    }

    func cancelRequests() {
        inFlight.values.forEach { $0.task.cancel() }
        inFlight.removeAll()
        for arrangement in grids.values {
            if case let .overview(bandCanvas) = arrangement {
                bandCanvas.cancelWork()
            }
        }
    }

    private func ensureOverviewCanvas(for geometry: PhotoGridGeometry) -> PhotoGridBandCanvas {
        if case let .overview(existing) = grids[geometry.columns] {
            if existing.metrics != PhotoGridBandMetrics(geometry: geometry) {
                existing.configure(geometry: geometry, source: makeBandSource(),
                                   transfer: initialBands.removeValue(forKey: geometry.columns))
            }
            return existing
        }
        let bandCanvas = PhotoGridBandCanvas(fillsMissingPlaceholders: false)
        bandCanvas.configure(geometry: geometry, source: makeBandSource(),
                             transfer: initialBands.removeValue(forKey: geometry.columns))
        grids[geometry.columns] = .overview(bandCanvas)
        return bandCanvas
    }

    private func display(_ frame: PhotoGridZoomFrame, opacity: CGFloat, inFront: Bool,
                         pageColor: CGColor) -> Bool {
        let geometry = frame.geometry
        let parent = inFront ? canvas : underlay

        if SquareGridLayout.coversHeader(columns: geometry.columns) {
            let bandCanvas = ensureOverviewCanvas(for: geometry)
            if bandCanvas.superview !== parent { parent.addSubview(bandCanvas) }
            bandCanvas.layer.position = .zero
            bandCanvas.layer.opacity = Float(opacity)
            bandCanvas.setFetchingEnabled(true, retainCachedBands: true)
            bandCanvas.updateLayout(viewport: canvas.bounds, scale: frame.scale, origin: frame.origin,
                                    overscanBands: 1, repositionLayers: opacity > 0 || bandCanvas.mountedBandCount == 0)
            return false
        }

        let layer: BrowsingLayer
        if case let .browsing(current) = grids[geometry.columns] {
            layer = current
        } else {
            layer = BrowsingLayer()
            grids[geometry.columns] = .browsing(layer)
        }
        if layer.view.superview !== parent { parent.addSubview(layer.view) }
        layer.view.layer.position = frame.origin
        layer.view.layer.setAffineTransform(CGAffineTransform(scaleX: frame.scale, y: frame.scale))
        layer.view.layer.opacity = Float(opacity)

        // Request the next row before it moves out from behind the scroll edge.
        let overscan = max(24, geometry.pitch * frame.scale)
        let expanded = canvas.bounds.insetBy(dx: 0, dy: -overscan)
        let rows = geometry.rows(intersecting: frame.localRect(for: expanded))
        layer.gutters.update(geometry: geometry, rows: rows, color: pageColor)

        let items = frame.items(in: expanded)
        let changed = items != layer.items
        if changed {
            layer.items = items
            let retained = Set(items)
            for item in layer.tiles.keys where !retained.contains(item) {
                if let view = layer.tiles.removeValue(forKey: item) { recycle(view) }
            }
            for item in items where layer.tiles[item] == nil {
                let view = spareTiles.popLast() ?? PhotoGridThumbnailView()
                view.layer.anchorPoint = .zero
                view.frame = geometry.frame(for: item)
                view.layer.cornerRadius = geometry.cornerRadius
                configure(view, item: item)
                layer.view.addSubview(view)
                layer.tiles[item] = view
            }
        }
        return changed
    }

    private func refreshBrowsingRequests(back: PhotoGridZoomFrame, front: PhotoGridZoomFrame?) {
        var visibleItems = Set<Int>()
        for frame in [back, front].compactMap({ $0 }) where !SquareGridLayout.coversHeader(columns: frame.geometry.columns) {
            if case let .browsing(layer) = grids[frame.geometry.columns] {
                visibleItems.formUnion(layer.items)
            }
        }
        guard visibleItems != visibleBrowsing else { return }
        visibleBrowsing = visibleItems
        for old in Array(inFlight.keys) where !visibleBrowsing.contains(old) {
            inFlight.removeValue(forKey: old)?.task.cancel()
        }
        if images.count > Self.maxCachedBrowsingImages {
            images = images.filter { visibleBrowsing.contains($0.key) }
        }
        if contents.count > Self.maxCachedBrowsingImages {
            contents = contents.filter { visibleBrowsing.contains($0.key) }
        }
        attempted.formIntersection(visibleBrowsing)
        guard !visibleBrowsing.isEmpty else {
            pending = []
            return
        }
        var onscreen = Set<Int>()
        for frame in [back, front].compactMap({ $0 }) where !SquareGridLayout.coversHeader(columns: frame.geometry.columns) {
            onscreen.formUnion(frame.items(in: canvas.bounds))
        }
        let missing = visibleBrowsing.filter {
            baseImages[$0] == nil && images[$0] == nil && !attempted.contains($0) && content(at: $0) != nil
        }
        let inViewport = missing.filter { onscreen.contains($0) }.sorted()
        let step = max(1, (inViewport.count + Self.maxRequests - 1) / Self.maxRequests)
        let spread = (0..<step).flatMap { offset in
            stride(from: offset, to: inViewport.count, by: step).map { inViewport[$0] }
        }
        pending = (spread + missing.filter { !onscreen.contains($0) }.sorted())[...]
        requestThumbnails()
    }

    private func recycle(_ view: PhotoGridThumbnailView) {
        view.removeFromSuperview()
        view.layer.setAffineTransform(.identity)
        view.image = nil
        if spareTiles.count < Self.maxSpareTiles { spareTiles.append(view) }
    }

    private func configure(_ view: PhotoGridThumbnailView, item: Int) {
        let itemContent = content(at: item)
        if baseImages[item] == nil && images[item] == nil {
            if let asset = fastLookup?.assetIDAt(item) ?? itemContent?.photo.assetLocalIdentifier {
                images[item] = AssetImageLoader.shared.cachedAnyThumbnail(
                    id: asset, preferredPixel: previewPixels, fallbackPixel: basePixels
                )
            } else if let photoID = fastLookup?.photoIDAt(item) ?? itemContent?.photo.id {
                let loader = ImageLoader.shared
                images[item] = loader.cachedThumbnail(for: photoID, maxPixel: previewPixels)
                    ?? loader.cachedThumbnail(for: photoID, maxPixel: basePixels)
                    ?? loader.anyCachedThumbnail(for: photoID)
            }
        }
        view.image = baseImages[item] ?? images[item]
        // Let already painted thumbnails in the other arrangement show through
        // until a missing preview arrives. Never assign a different photo as a fallback.
        view.backgroundColor = .clear
        let selected = isEditing && (fastLookup?.isSelectedAt(item) ?? itemContent?.isSelected ?? false)
        view.setSelection(editing: isEditing, selected: selected)
    }

    private func requestThumbnails() {
        while inFlight.count < Self.maxRequests, let item = pending.popFirst() {
            guard let photo = content(at: item)?.photo else { continue }
            attempted.insert(item)
            let token = UUID()
            let pixels = previewPixels
            let task = Task { @MainActor [weak self] in
                let image = await PhotoImage.thumbnail(for: photo, maxPixel: pixels, onDegraded: { [weak self] preview in
                    Task { @MainActor in
                        guard let self, self.inFlight[item]?.token == token,
                              self.baseImages[item] == nil, self.images[item] == nil else { return }
                        self.displayThumbnail(preview, at: item)
                    }
                })
                guard !Task.isCancelled, let self, inFlight[item]?.token == token else { return }
                inFlight[item] = nil
                if let image { displayThumbnail(image, at: item) }
                requestThumbnails()
            }
            inFlight[item] = ThumbnailRequest(token: token, task: task)
        }
    }

    private func displayThumbnail(_ image: UIImage, at item: Int) {
        images[item] = image
        for arrangement in grids.values {
            if case let .browsing(layer) = arrangement {
                layer.tiles[item]?.image = image
            }
        }
    }
}
