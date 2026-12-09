import UIKit

final class SquareGridLayout: UICollectionViewLayout {
    nonisolated static let zoomStops = [1, 3, 5, 15, 30]
    nonisolated static let columnRange = zoomStops[0]...zoomStops[zoomStops.count - 1]
    nonisolated static let largestBrowsingDensity = 5
    nonisolated static let overviewElementKind = "PhotoGridOverview"
    static let bottomPadding: CGFloat = 20

    static func defaultColumns(forWidth width: CGFloat, isRegular: Bool) -> Int {
        if !isRegular { return 3 }
        let columns = PageLayout.gridColumns(width: min(width, PageLayout.browseWidth) - PhotoGridGeometry.margin * 2,
            minimum: 144, spacing: PhotoGridGeometry.browsingSpacing, maximum: largestBrowsingDensity)
        return nearestStop(to: columns)
    }

    static func initialFilteredColumns(preferred: Int, defaultColumns: Int, count: Int) -> Int {
        let columns = preferred > 0 ? nearestStop(to: preferred) : defaultColumns
        return coversHeader(columns: columns) && count <= columns ? defaultColumns : columns
    }

    static func nearestStop(to columns: Int) -> Int {
        let bounded = columns.clamped(to: columnRange)
        return zoomStops.min { abs($0 - bounded) < abs($1 - bounded) } ?? 3
    }

    nonisolated static func coversHeader(columns: Int) -> Bool {
        columns > largestBrowsingDensity
    }

    func tapZoomColumns() -> Int? {
        guard Self.coversHeader(columns: columns) else { return nil }
        return Self.zoomStops.last { $0 < columns }
    }

    struct Anchor {
        let indexPath: IndexPath
        let tilePoint: CGPoint
        var viewportPoint: CGPoint

        func point(in frame: CGRect) -> CGPoint {
            CGPoint(x: frame.minX + tilePoint.x * frame.width, y: frame.minY + tilePoint.y * frame.height)
        }
    }

    private(set) var columns: Int
    private var leadingSlots = 0
    private(set) var geometry = PhotoGridGeometry(width: 0, columns: 3, count: 0)
    /// When enabled, overview densities (`columns > largestBrowsingDensity`) are painted by
    /// `PhotoGridBandCanvas` instead of instantiating hundreds/thousands of `UICollectionViewCell`s.
    var usesOverviewBands = false
    var isRenderingOverviewBands: Bool { usesOverviewBands && Self.coversHeader(columns: columns) }
    var tileSide: CGFloat { geometry.side }

    init(columns: Int = 3) {
        self.columns = Self.nearestStop(to: columns)
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override class var layoutAttributesClass: AnyClass { PhotoGridLayoutAttributes.self }

    override func prepare() {
        super.prepare()
        geometry = geometry(for: columns)
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: geometry.width, height: geometry.height)
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        collectionView?.bounds.width != newBounds.width
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        if isRenderingOverviewBands {
            guard let overview = overviewLayoutAttributes(), overview.frame.intersects(rect) else { return [] }
            return [overview]
        }
        return geometry.items(intersecting: rect).compactMap { item in
            let attributes = attributes(for: IndexPath(item: item, section: 0))
            return attributes.frame.intersects(rect) ? attributes : nil
        }
    }

    override func layoutAttributesForSupplementaryView(ofKind elementKind: String,
                                                       at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard isRenderingOverviewBands,
              elementKind == Self.overviewElementKind,
              indexPath.section == 0, indexPath.item == 0 else { return nil }
        return overviewLayoutAttributes()
    }

    private func overviewLayoutAttributes() -> UICollectionViewLayoutAttributes? {
        guard geometry.count > 0, geometry.width > 0 else { return nil }
        let attributes = PhotoGridLayoutAttributes(
            forSupplementaryViewOfKind: Self.overviewElementKind,
            with: IndexPath(item: 0, section: 0)
        )
        attributes.frame = CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height)
        return attributes
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item < geometry.count else { return nil }
        return attributes(for: indexPath)
    }

    func indexPath(at contentPoint: CGPoint) -> IndexPath? {
        guard geometry.count > 0, geometry.width > 0 else { return nil }
        let nominalRow = Int(floor((contentPoint.y - PhotoGridGeometry.top) / geometry.pitch))
        let nominalCol = Int(floor((contentPoint.x - PhotoGridGeometry.margin) / geometry.pitch))
        let margin = geometry.alignsTileEdges ? 1 : 0
        for row in max(0, nominalRow - margin)...(nominalRow + margin) {
            for col in max(0, nominalCol - margin)...min(geometry.columns - 1, nominalCol + margin) {
                let item = geometry.item(at: PhotoGridGeometry.Slot(row: row, column: col))
                guard item >= 0, item < geometry.count else { continue }
                if geometry.frame(for: item).contains(contentPoint) {
                    return IndexPath(item: item, section: 0)
                }
            }
        }
        return nil
    }

    func anchor(at viewportPoint: CGPoint) -> Anchor? {
        guard let cv = collectionView, geometry.count > 0 else { return nil }
        let point = CGPoint(x: viewportPoint.x + cv.bounds.minX, y: viewportPoint.y + cv.bounds.minY)
        let target: (indexPath: IndexPath, frame: CGRect)?
        if let direct = indexPath(at: point) {
            target = (direct, geometry.frame(for: direct.item))
        } else {
            let visibleItems = geometry.items(intersecting: cv.bounds)
            guard !visibleItems.isEmpty else { return nil }
            let clampedX = point.x.clamped(to: cv.bounds.minX...cv.bounds.maxX)
            let clampedY = point.y.clamped(to: cv.bounds.minY...cv.bounds.maxY)
            let totalRows = (geometry.count + geometry.leadingSlots + geometry.columns - 1) / geometry.columns
            guard totalRows > 0 else { return nil }
            let centerRow = Int(floor((clampedY - PhotoGridGeometry.top) / geometry.pitch))
                .clamped(to: 0...(totalRows - 1))
            let centerCol = Int(floor((clampedX - PhotoGridGeometry.margin) / geometry.pitch))
                .clamped(to: 0...(geometry.columns - 1))
            let minRow = max(0, centerRow - 1)
            let maxRow = min(totalRows - 1, centerRow + 1)
            let minCol = max(0, centerCol - 1)
            let maxCol = min(geometry.columns - 1, centerCol + 1)
            var best: (item: Int, frame: CGRect, dist: CGFloat)?
            for row in minRow...maxRow {
                for col in minCol...maxCol {
                    let item = geometry.item(at: PhotoGridGeometry.Slot(row: row, column: col))
                    guard visibleItems.contains(item) else { continue }
                    let frame = geometry.frame(for: item)
                    guard frame.intersects(cv.bounds) else { continue }
                    let dist = distance(from: point, to: frame)
                    if best == nil || dist < best!.dist { best = (item, frame, dist) }
                }
            }
            if best == nil {
                // Fallback for edge clamp beyond a partial first/last row.
                let edgeItem = point.y < geometry.frame(for: visibleItems.lowerBound).minY
                    ? visibleItems.lowerBound : (visibleItems.upperBound - 1)
                let frame = geometry.frame(for: edgeItem)
                best = (edgeItem, frame, distance(from: point, to: frame))
            }
            target = best.map { (IndexPath(item: $0.item, section: 0), $0.frame) }
        }
        guard let target else { return nil }
        var anchor = Anchor(indexPath: target.indexPath, tilePoint: CGPoint(
            x: ((point.x - target.frame.minX) / target.frame.width).clamped(to: 0...1),
            y: ((point.y - target.frame.minY) / target.frame.height).clamped(to: 0...1)
        ), viewportPoint: .zero)
        let focalPoint = anchor.point(in: target.frame)
        anchor.viewportPoint = CGPoint(x: focalPoint.x - cv.bounds.minX, y: focalPoint.y - cv.bounds.minY)
        return anchor
    }

    func zoomLeadingSlots(for anchor: Anchor) -> [Int: Int] {
        guard let cv = collectionView else { return [:] }
        let top = -cv.adjustedContentInset.top
        // Keep the existing grid still at gesture start. At other densities, put
        // the focal photo in the column nearest the fingers, as in Photo Grid Lab.
        var slots = [columns: geometry.leadingSlots]
        guard cv.contentOffset.y > top + 1 else { return slots }
        let focalX = anchor.viewportPoint.x + cv.bounds.minX
        let item = anchor.indexPath.item
        for columns in Self.zoomStops where slots[columns] == nil {
            let next = geometry(for: columns)
            let insets = insets(for: columns)
            let nextTop = -insets.top
            guard next.height + insets.bottom > nextTop + cv.bounds.height else { continue }
            let x = focalX - PhotoGridGeometry.margin - anchor.tilePoint.x * next.side
            let column = Int((x / next.pitch).rounded()).clamped(to: 0...(columns - 1))
            let leading = (column - item % columns + columns) % columns
            let aligned = geometry(for: columns, leadingSlots: leading)
            if offset(for: anchor, in: aligned, cv: cv) > nextTop { slots[columns] = leading }
        }
        return slots
    }

    func alignedViewportY(for anchor: Anchor, columns: Int, leadingSlots: Int) -> CGFloat {
        guard let cv = collectionView else { return anchor.viewportPoint.y }
        let next = geometry(for: columns, leadingSlots: leadingSlots)
        let frame = next.frame(for: anchor.indexPath.item)
        return anchor.point(in: frame).y - offset(for: anchor, in: next, cv: cv)
    }

    func update(columns: Int, leadingSlots: Int = 0, around anchor: Anchor?) {
        guard let cv = collectionView else { return }
        let columns = Self.nearestStop(to: columns)
        let next = geometry(for: columns, leadingSlots: leadingSlots)
        let currentOffset = cv.contentOffset.y
        let targetOffset = anchor.flatMap {
            $0.indexPath.item < next.count ? offset(for: $0, in: next, cv: cv) : nil
        }
        guard self.columns != columns || geometry.leadingSlots != leadingSlots
            || abs((targetOffset ?? currentOffset) - currentOffset) >= 0.01 else { return }
        self.columns = columns
        self.leadingSlots = leadingSlots
        (cv as? PhotoGridCollectionView)?.updateGalleryTopInset()
        let context = UICollectionViewLayoutInvalidationContext()
        if let targetOffset {
            context.contentOffsetAdjustment.y = targetOffset - cv.contentOffset.y
        }
        invalidateLayout(with: context)
        cv.layoutIfNeeded()
    }

    func geometry(for columns: Int, leadingSlots: Int? = nil) -> PhotoGridGeometry {
        guard let cv = collectionView else { return geometry }
        let inset = cv.adjustedContentInset
        return PhotoGridGeometry(width: max(0, cv.bounds.width - inset.left - inset.right), columns: columns,
            count: cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0,
            leadingSlots: leadingSlots ?? (columns == self.columns ? self.leadingSlots : 0),
            displayScale: cv.traitCollection.displayScale)
    }

    private func offset(for anchor: Anchor, in geometry: PhotoGridGeometry, cv: UICollectionView) -> CGFloat {
        let point = anchor.point(in: geometry.frame(for: anchor.indexPath.item))
        let inset = insets(for: geometry.columns)
        let top = -inset.top
        let bottom = max(top, geometry.height + inset.bottom - cv.bounds.height)
        return (point.y - anchor.viewportPoint.y).clamped(to: top...bottom)
    }

    func insets(for columns: Int) -> UIEdgeInsets {
        if let grid = collectionView as? PhotoGridCollectionView { return grid.galleryInsets(for: columns) }
        return collectionView?.adjustedContentInset ?? .zero
    }

    private func attributes(for indexPath: IndexPath) -> UICollectionViewLayoutAttributes {
        let attributes = PhotoGridLayoutAttributes(forCellWith: indexPath)
        attributes.frame = geometry.frame(for: indexPath.item)
        attributes.thumbnailCornerRadius = geometry.cornerRadius
        return attributes
    }

    private func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, point.x - rect.maxX, 0)
        let dy = max(rect.minY - point.y, point.y - rect.maxY, 0)
        return dx * dx + dy * dy
    }
}

final class PhotoGridLayoutAttributes: UICollectionViewLayoutAttributes {
    // Set only while preparing attributes, before UIKit copies or compares them.
    nonisolated(unsafe) var thumbnailCornerRadius: CGFloat = 0

    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone) as! PhotoGridLayoutAttributes
        copy.thumbnailCornerRadius = thumbnailCornerRadius
        return copy
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? PhotoGridLayoutAttributes,
              thumbnailCornerRadius == other.thumbnailCornerRadius else { return false }
        return super.isEqual(other)
    }
}

/// One density of the gallery, with constant-time row and frame lookup.
struct PhotoGridGeometry {
    struct Slot: Hashable {
        let row: Int
        let column: Int
    }

    static let browsingSpacing: CGFloat = 1.5
    static let margin: CGFloat = 0
    static let top: CGFloat = 0

    let width: CGFloat
    let columns: Int
    let count: Int
    let leadingSlots: Int
    let displayScale: CGFloat
    let spacing: CGFloat
    let pitch: CGFloat

    init(width: CGFloat, columns: Int, count: Int, leadingSlots: Int = 0, displayScale: CGFloat = 0) {
        self.width = width
        self.columns = columns
        self.count = count
        self.leadingSlots = leadingSlots
        self.displayScale = displayScale
        switch columns {
        case ..<4: spacing = Self.browsingSpacing
        case 4...5: spacing = 1
        default: spacing = 0
        }
        pitch = max(spacing + 1, (width - 2 * Self.margin + spacing) / CGFloat(columns))
    }

    var side: CGFloat { pitch - spacing }
    var cornerRadius: CGFloat { min(2, side * 0.12) * spacing / Self.browsingSpacing }
    var alignsTileEdges: Bool { spacing == 0 && displayScale > 0 }
    var height: CGFloat { count > 0 ? frame(for: count - 1).maxY : 0 }

    func topInset(for headerHeight: CGFloat) -> CGFloat {
        // Keep a short overview reachable when its photos would fit behind the toolbar.
        SquareGridLayout.coversHeader(columns: columns) && height >= headerHeight + pitch ? 0 : headerHeight
    }

    func frame(for item: Int) -> CGRect {
        frame(at: slot(for: item))
    }

    func slot(for item: Int) -> Slot {
        let position = item + leadingSlots
        return Slot(row: position / columns, column: position % columns)
    }

    func frame(at slot: Slot, scale: CGFloat = 1, origin: CGPoint = .zero) -> CGRect {
        let step = pitch * scale
        let x = origin.x + Self.margin * scale
        let y = origin.y + Self.top * scale
        let left = x + CGFloat(slot.column) * step
        let top = y + CGFloat(slot.row) * step
        guard spacing == 0 else { return CGRect(x: left, y: top, width: side * scale, height: side * scale) }
        // Snap shared edges, so adjacent tiles cover every pixel even when the
        // viewport width cannot be divided evenly by the number of columns.
        let right = pixelBoundary(x + CGFloat(slot.column + 1) * step)
        let bottom = pixelBoundary(y + CGFloat(slot.row + 1) * step)
        let alignedLeft = pixelBoundary(left)
        let alignedTop = pixelBoundary(top)
        return CGRect(x: alignedLeft, y: alignedTop, width: right - alignedLeft, height: bottom - alignedTop)
    }

    private func pixelBoundary(_ position: CGFloat) -> CGFloat {
        guard displayScale > 0 else { return position }
        return (position * displayScale).rounded() / displayScale
    }

    func item(at slot: Slot) -> Int {
        slot.row * columns + slot.column - leadingSlots
    }

    func rows(intersecting rect: CGRect) -> Range<Int> {
        // Include candidate rows whose snapped edge crosses the nominal bounds.
        let outset = alignsTileEdges ? 0.5 / displayScale : 0
        let first = max(0, Int(floor((rect.minY - Self.top - outset) / pitch)))
        let end = max(first, Int(ceil((rect.maxY - Self.top + outset) / pitch)))
        return first..<end
    }

    func items(intersecting rect: CGRect) -> Range<Int> {
        let rows = rows(intersecting: rect)
        let first = (rows.lowerBound * columns - leadingSlots).clamped(to: 0...count)
        let end = (rows.upperBound * columns - leadingSlots).clamped(to: 0...count)
        return first..<end
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(range.upperBound, max(range.lowerBound, self))
    }
}
