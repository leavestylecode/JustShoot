import CoreGraphics
import UIKit

/// Exact pixel-aligned geometry for splitting a dense zero-spacing grid (`15`/`30` columns)
/// into horizontal row-band textures, keeping layer count O(viewportHeight / bandHeight).
struct PhotoGridBandMetrics: Equatable, Sendable {
    let width: CGFloat
    let columns: Int
    let count: Int
    let leadingSlots: Int
    let displayScale: CGFloat
    let effectiveScale: CGFloat
    let pitch: CGFloat
    let rowsPerBand: Int
    let totalRows: Int
    let bandCount: Int
    let pixelWidth: Int
    let thumbnailBucket: Int

    init(geometry: PhotoGridGeometry) {
        width = geometry.width
        columns = max(1, geometry.columns)
        count = max(0, geometry.count)
        leadingSlots = max(0, geometry.leadingSlots)
        displayScale = geometry.displayScale
        let scale = geometry.displayScale > 0 ? geometry.displayScale : 2
        effectiveScale = scale
        pitch = geometry.pitch
        let tilePx = max(1, geometry.pitch * scale)
        rowsPerBand = max(2, min(8, Int(floor(360 / tilePx))))
        totalRows = count > 0 ? (count + leadingSlots + columns - 1) / columns : 0
        bandCount = totalRows > 0 ? (totalRows + rowsPerBand - 1) / rowsPerBand : 0
        pixelWidth = max(1, Int((geometry.width * scale).rounded()))
        thumbnailBucket = AssetImageLoader.overviewPixelBucket(for: Int(ceil(tilePx)))
    }

    var isValid: Bool { width > 0 && count > 0 && bandCount > 0 }

    func rowRange(forBand band: Int) -> Range<Int> {
        let start = band * rowsPerBand
        let end = min(totalRows, start + rowsPerBand)
        return start..<max(start, end)
    }

    func itemRange(forBand band: Int) -> Range<Int> {
        let rows = rowRange(forBand: band)
        let lower = max(0, min(count, rows.lowerBound * columns - leadingSlots))
        let upper = max(lower, min(count, rows.upperBound * columns - leadingSlots))
        return lower..<upper
    }

    func bandIndex(forItem item: Int) -> Int {
        guard count > 0, item >= 0, item < count else { return 0 }
        let row = (item + leadingSlots) / columns
        return min(bandCount - 1, max(0, row / rowsPerBand))
    }

    func bands(intersecting localRect: CGRect) -> Range<Int> {
        guard isValid, !localRect.isNull, !localRect.isEmpty else { return 0..<0 }
        let outset = displayScale > 0 ? 0.5 / displayScale : 0
        let firstRow = max(0, Int(floor((localRect.minY - outset) / pitch)))
        let endRow = min(totalRows, max(firstRow, Int(ceil((localRect.maxY + outset) / pitch))))
        guard firstRow < endRow else { return 0..<0 }
        let firstBand = firstRow / rowsPerBand
        let lastBand = (endRow - 1) / rowsPerBand
        return firstBand..<(lastBand + 1)
    }

    func pixelBounds(forBand band: Int) -> (topPx: Int, bottomPx: Int) {
        let rows = rowRange(forBand: band)
        let topPx = Int((CGFloat(rows.lowerBound) * pitch * effectiveScale).rounded())
        let bottomPx = Int((CGFloat(rows.upperBound) * pitch * effectiveScale).rounded())
        return (topPx, max(topPx + 1, bottomPx))
    }

    func pointFrame(forBand band: Int, scale: CGFloat = 1, origin: CGPoint = .zero) -> CGRect {
        let rows = rowRange(forBand: band)
        let step = pitch * scale
        let left = pixelBoundary(origin.x)
        let right = pixelBoundary(origin.x + width * scale)
        let top = pixelBoundary(origin.y + CGFloat(rows.lowerBound) * step)
        let bottom = pixelBoundary(origin.y + CGFloat(rows.upperBound) * step)
        return CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }

    private func pixelBoundary(_ position: CGFloat) -> CGFloat {
        guard displayScale > 0 else { return position }
        return (position * displayScale).rounded() / displayScale
    }
}

/// Transferable rasterized bands shared between resting overview and zoom overlay for 0 ms handoff.
struct PhotoGridBandTransfer: Sendable {
    struct Entry: Sendable {
        let image: CGImage
        let isOpaque: Bool
        let loadedCount: Int
        let exactCount: Int
        let validCount: Int
        let selectionDigest: Int
        let hasPlaceholderFill: Bool
    }

    let metrics: PhotoGridBandMetrics
    let entries: [Int: Entry]
}

/// Pure off-main-thread rasterizer for one row band.
private enum PhotoGridBandRenderer {
    struct RGBA: Sendable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: UIColor) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
                self.r = r; self.g = g; self.b = b; self.a = a
            } else if color.getWhite(&r, alpha: &a) {
                self.r = r; self.g = r; self.b = r; self.a = a
            } else {
                self.r = 0.5; self.g = 0.5; self.b = 0.5; self.a = 0.2
            }
        }
    }

    struct Job: Sendable {
        let metrics: PhotoGridBandMetrics
        let band: Int
        let assetIDs: [String?]
        let localImages: [UIImage?]
        let hasLocalExact: [Bool]?
        let selected: [Bool]?
        let validCount: Int
        let selectionDigest: Int
        let placeholder: RGBA?
        let checkmark: CGImage?
        let isRTL: Bool
    }

    struct Output: Sendable {
        let entry: PhotoGridBandTransfer.Entry?
        let missingItems: [Int]
        let missingAssetIDs: [String]
        let upgradeItems: [Int]
        let upgradeAssetIDs: [String]
        let firstImage: UIImage?
    }

    static let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.justshoot.grid-band-render"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 1))
        return q
    }()

    static let checkmarkBadge: CGImage? = {
        let cfg = UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)
            .applying(UIImage.SymbolConfiguration(paletteColors: [.white, .systemBlue]))
        guard let symbol = UIImage(systemName: "checkmark.circle.fill", withConfiguration: cfg) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: symbol.size, format: format).image { _ in
            symbol.draw(in: CGRect(origin: .zero, size: symbol.size))
        }
        return rendered.cgImage
    }()

    static func render(_ job: Job) -> Output {
        let metrics = job.metrics
        let rows = metrics.rowRange(forBand: job.band)
        guard !rows.isEmpty else {
            return Output(entry: nil, missingItems: [], missingAssetIDs: [],
                          upgradeItems: [], upgradeAssetIDs: [], firstImage: nil)
        }
        let (topPx, bottomPx) = metrics.pixelBounds(forBand: job.band)
        let widthPx = metrics.pixelWidth
        let heightPx = bottomPx - topPx
        guard widthPx > 0, heightPx > 0 else {
            return Output(entry: nil, missingItems: [], missingAssetIDs: [],
                          upgradeItems: [], upgradeAssetIDs: [], firstImage: nil)
        }

        let columns = metrics.columns
        let leading = metrics.leadingSlots
        let count = metrics.count
        let totalSlots = rows.count * columns
        let bucket = metrics.thumbnailBucket
        let assetLoader = AssetImageLoader.shared

        // Resolve PhotoKit thumbnail caches off the main thread so cold 1,445-tile
        // bands never allocate thousands of NSString keys on @MainActor.
        var resolvedImages = job.localImages
        var loadedCount = 0
        var exactCount = 0
        var missingItems: [Int] = []
        var missingAssetIDs: [String] = []
        var upgradeItems: [Int] = []
        var upgradeAssetIDs: [String] = []
        var firstImage: UIImage?

        for row in rows {
            let localRowOffset = (row - rows.lowerBound) * columns
            for col in 0..<columns {
                let item = row * columns + col - leading
                guard item >= 0, item < count else { continue }
                let slot = localRowOffset + col
                if let local = resolvedImages[slot] {
                    loadedCount += 1
                    if firstImage == nil { firstImage = local }
                    if job.hasLocalExact?[slot] ?? true {
                        exactCount += 1
                    } else {
                        upgradeItems.append(item)
                    }
                } else if let aid = job.assetIDs[slot] {
                    if let hit = assetLoader.cachedOverviewThumbnail(id: aid, preferredPixel: bucket) {
                        resolvedImages[slot] = hit.image
                        loadedCount += 1
                        if firstImage == nil { firstImage = hit.image }
                        if hit.isExactOrLarger {
                            exactCount += 1
                        } else {
                            upgradeItems.append(item)
                            upgradeAssetIDs.append(aid)
                        }
                    } else {
                        missingItems.append(item)
                        missingAssetIDs.append(aid)
                    }
                } else {
                    missingItems.append(item)
                }
            }
        }

        // Avoid allocating a backing buffer for a completely empty transparent zoom band.
        if loadedCount == 0 && job.placeholder == nil && job.selected == nil {
            return Output(entry: nil, missingItems: missingItems, missingAssetIDs: missingAssetIDs,
                          upgradeItems: upgradeItems, upgradeAssetIDs: upgradeAssetIDs, firstImage: nil)
        }

        let hasEmptySlots = job.validCount < totalSlots
        let isOpaque = !hasEmptySlots && loadedCount == job.validCount
        let alphaInfo: CGImageAlphaInfo = isOpaque ? .noneSkipFirst : .premultipliedFirst
        let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(data: nil, width: widthPx, height: heightPx, bitsPerComponent: 8,
                                  bytesPerRow: widthPx * 4, space: AssetImageLoader.overviewColorSpace,
                                  bitmapInfo: bitmapInfo) else {
            return Output(entry: nil, missingItems: missingItems, missingAssetIDs: missingAssetIDs,
                          upgradeItems: upgradeItems, upgradeAssetIDs: upgradeAssetIDs, firstImage: firstImage)
        }

        let scale = metrics.effectiveScale
        let pitchPx = metrics.pitch * scale

        // Precompute exact shared column pixel boundaries once per band.
        var colEdges = [Int](repeating: 0, count: columns + 1)
        for col in 0...columns {
            colEdges[col] = Int((CGFloat(col) * pitchPx).rounded())
        }

        let placeholder = job.placeholder
        let dimSelection = job.selected != nil
        let badge = job.checkmark
        let tilePointSide = metrics.pitch
        let badgeScale = min(1, tilePointSide / 52)
        let badgeW = badge.map { CGFloat($0.width) / 3 * badgeScale * scale } ?? 0
        let badgeH = badge.map { CGFloat($0.height) / 3 * badgeScale * scale } ?? 0
        let badgePadding = 5 * badgeScale * scale

        for row in rows {
            let rowTopPx = Int((CGFloat(row) * pitchPx).rounded()) - topPx
            let rowBottomPx = Int((CGFloat(row + 1) * pitchPx).rounded()) - topPx
            let tileH = rowBottomPx - rowTopPx
            guard tileH > 0 else { continue }
            let cgY = CGFloat(heightPx - rowBottomPx)
            let localRowOffset = (row - rows.lowerBound) * columns

            for col in 0..<columns {
                let item = row * columns + col - leading
                guard item >= 0, item < count else { continue }
                let leftPx = colEdges[col]
                let tileW = colEdges[col + 1] - leftPx
                guard tileW > 0 else { continue }
                let dest = CGRect(x: CGFloat(leftPx), y: cgY, width: CGFloat(tileW), height: CGFloat(tileH))
                let slotIndex = localRowOffset + col

                if let image = resolvedImages[slotIndex] {
                    drawTile(image, in: dest, widthPx: tileW, heightPx: tileH, context: ctx)
                } else if let placeholder {
                    ctx.setFillColor(red: placeholder.r, green: placeholder.g, blue: placeholder.b, alpha: placeholder.a)
                    ctx.fill(dest)
                }

                if dimSelection, job.selected?[slotIndex] == true {
                    ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.4)
                    ctx.fill(dest)
                    if let badge, tilePointSide >= 18, badgeW >= 4, badgeH >= 4 {
                        let bx = job.isRTL
                            ? dest.minX + badgePadding
                            : dest.maxX - badgeW - badgePadding
                        let by = dest.minY + badgePadding
                        ctx.interpolationQuality = .medium
                        ctx.draw(badge, in: CGRect(x: bx, y: by, width: badgeW, height: badgeH))
                    }
                }
            }
        }

        let entry = ctx.makeImage().map {
            PhotoGridBandTransfer.Entry(
                image: $0,
                isOpaque: isOpaque,
                loadedCount: loadedCount,
                exactCount: exactCount,
                validCount: job.validCount,
                selectionDigest: job.selectionDigest,
                hasPlaceholderFill: placeholder != nil && loadedCount < job.validCount
            )
        }
        return Output(entry: entry, missingItems: missingItems, missingAssetIDs: missingAssetIDs,
                      upgradeItems: upgradeItems, upgradeAssetIDs: upgradeAssetIDs, firstImage: firstImage)
    }

    private static func drawTile(_ image: UIImage, in dest: CGRect, widthPx: Int, heightPx: Int,
                                 context: CGContext) {
        guard let cg = image.cgImage else { return }
        let sourceCG: CGImage
        if image.imageOrientation == .up {
            let srcW = cg.width
            let srcH = cg.height
            if srcW == srcH {
                sourceCG = cg
            } else {
                let cropSide = min(srcW, srcH)
                let cropRect = CGRect(x: (srcW - cropSide) / 2, y: (srcH - cropSide) / 2,
                                      width: cropSide, height: cropSide)
                sourceCG = cg.cropping(to: cropRect) ?? cg
            }
        } else if let upright = AssetImageLoader.makeOpaqueSquare(image, side: max(widthPx, heightPx))?.cgImage {
            sourceCG = upright
        } else {
            sourceCG = cg
        }
        context.interpolationQuality = (sourceCG.width == widthPx && sourceCG.height == heightPx) ? .none : .low
        context.draw(sourceCG, in: dest)
    }
}

/// Band layer that supports synchronous snapshot rasterization (`layer.render(in:)`)
/// without ever blocking live 120 Hz Core Animation transactions.
final class PhotoGridBandTileLayer: CALayer {
    nonisolated(unsafe) var synchronousRender: (@MainActor () -> PhotoGridBandTransfer.Entry?)?

    override init() {
        super.init()
        anchorPoint = .zero
        contentsGravity = .resize
        allowsEdgeAntialiasing = false
        actions = [
            "contents": NSNull(),
            "position": NSNull(),
            "bounds": NSNull(),
            "frame": NSNull(),
            "opacity": NSNull(),
            "hidden": NSNull(),
            "transform": NSNull()
        ]
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func render(in ctx: CGContext) {
        if contents == nil, Thread.isMainThread, let render = synchronousRender {
            let entry = MainActor.assumeIsolated { render() }
            if let entry {
                contents = entry.image
                isOpaque = entry.isOpaque
            }
        }
        super.render(in: ctx)
    }
}

/// Shared data provider for both resting overview and zoom overlay band layers.
@MainActor
struct PhotoGridBandSource {
    let assetIDAt: (Int) -> String?
    let photoIDAt: (Int) -> UUID?
    let photoAt: (Int) -> Photo?
    let isSelectedAt: (Int) -> Bool
    let overrideImageAt: (Int) -> UIImage?
    let isEditing: Bool
    let hasSelection: Bool
}

/// Renders and streams horizontal row-band textures for a dense overview grid (`15`/`30` columns).
/// Used both as the resting content of `PhotoGridCollectionView` and as a `GridLayer` inside `PhotoGridZoomOverlay`.
@MainActor
final class PhotoGridBandCanvas: UIView {
    private static let maxCachedBands = 24
    private static let maxConcurrentFetches = 24
    private static let flushDelayNanoseconds: UInt64 = 24_000_000

    let fillsMissingPlaceholders: Bool
    private(set) var metrics = PhotoGridBandMetrics(geometry: PhotoGridGeometry(width: 0, columns: 15, count: 0))
    private var source: PhotoGridBandSource?
    private var entries: [Int: PhotoGridBandTransfer.Entry] = [:]
    private var mountedLayers: [Int: PhotoGridBandTileLayer] = [:]
    private var spareLayers: [PhotoGridBandTileLayer] = []
    private var inFlightRenders: [Int: (generation: UInt64, operation: Operation)] = [:]
    private var dirtyBands: Set<Int> = []
    private var flushTask: Task<Void, Never>?
    private var renderGeneration: UInt64 = 0
    private var visibleBands: Range<Int> = 0..<0
    private var mountedBands: Range<Int> = 0..<0
    private var lastScale: CGFloat = 1
    private var lastOrigin: CGPoint = .zero
    private var isFetchingEnabled = true

    // Bounded thumbnail fetch state for cold overview rows.
    private var fetchedLegacyImages: [Int: UIImage] = [:]
    private var inFlightFetches: [Int: Task<Void, Never>] = [:]
    private var resolveTask: Task<Void, Never>?
    private var pendingMissing: ArraySlice<Int> = []
    private var pendingUpgrades: ArraySlice<Int> = []
    private var pendingResolveAssetIDs: [String] = []
    private var queuedOrAttempted: Set<Int> = []
    private var upgradedOrAttempted: Set<Int> = []

    var onFirstImageLoaded: ((UIImage) -> Void)?
    var mountedBandCount: Int { mountedLayers.count }

    init(fillsMissingPlaceholders: Bool) {
        self.fillsMissingPlaceholders = fillsMissingPlaceholders
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.anchorPoint = .zero
        layer.allowsGroupOpacity = false
        backgroundColor = .clear
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            if self.fillsMissingPlaceholders {
                self.invalidateIncompleteBands()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(geometry: PhotoGridGeometry, source: PhotoGridBandSource,
                   transfer: PhotoGridBandTransfer? = nil, forceReload: Bool = false) {
        let next = PhotoGridBandMetrics(geometry: geometry)
        self.source = source
        let metricsChanged = next != metrics
        if metricsChanged || forceReload {
            cancelWork()
            entries.removeAll()
            fetchedLegacyImages.removeAll()
            queuedOrAttempted.removeAll()
            upgradedOrAttempted.removeAll()
            for tile in mountedLayers.values { recycleLayer(tile) }
            mountedLayers.removeAll()
            mountedBands = 0..<0
            visibleBands = 0..<0
            metrics = next
        }
        if let transfer, transfer.metrics == next {
            for (band, entry) in transfer.entries {
                entries[band] = entry
                if let tile = mountedLayers[band] {
                    tile.contents = entry.image
                    tile.isOpaque = entry.isOpaque
                }
            }
        }
    }

    func updateSource(_ source: PhotoGridBandSource, invalidateAllBands: Bool = false,
                      invalidateSelectionOnly: Bool = false) {
        self.source = source
        if invalidateAllBands {
            cancelWork()
            entries.removeAll()
            fetchedLegacyImages.removeAll()
            queuedOrAttempted.removeAll()
            upgradedOrAttempted.removeAll()
            for (band, tile) in mountedLayers {
                tile.contents = nil
                dirtyBands.insert(band)
            }
            flushDirtyBandsImmediately()
            enqueueIncompleteMountedBands()
        } else if invalidateSelectionOnly {
            for band in mountedBands {
                if let entry = entries[band], entry.selectionDigest == selectionDigest(forBand: band) {
                    continue
                }
                dirtyBands.insert(band)
            }
            for band in entries.keys where !mountedBands.contains(band) {
                if let entry = entries[band], entry.selectionDigest != selectionDigest(forBand: band) {
                    entries.removeValue(forKey: band)
                }
            }
            if !dirtyBands.isEmpty { flushDirtyBandsImmediately() }
        }
    }

    func setFetchingEnabled(_ enabled: Bool, retainCachedBands: Bool = true) {
        if isFetchingEnabled == enabled && (enabled || retainCachedBands) { return }
        isFetchingEnabled = enabled
        if !enabled {
            cancelFetches()
            if !retainCachedBands {
                cancelRenders()
                entries.removeAll()
                for tile in mountedLayers.values { tile.contents = nil }
            }
        } else if !mountedBands.isEmpty {
            for band in mountedBands where entries[band] == nil {
                dirtyBands.insert(band)
            }
            if !dirtyBands.isEmpty { flushDirtyBandsImmediately() }
            enqueueIncompleteMountedBands()
        }
    }

    func purgeOffscreenCache() {
        for band in Array(entries.keys) where !mountedBands.contains(band) {
            entries.removeValue(forKey: band)
        }
    }

    func updateLayout(viewport: CGRect, scale: CGFloat = 1, origin: CGPoint = .zero,
                      overscanBands: Int = 2, repositionLayers: Bool = true) {
        guard metrics.isValid, !viewport.isEmpty, scale > 0 else {
            for tile in mountedLayers.values { recycleLayer(tile) }
            mountedLayers.removeAll()
            mountedBands = 0..<0
            visibleBands = 0..<0
            return
        }
        lastScale = scale
        lastOrigin = origin

        let localViewport = CGRect(
            x: (viewport.minX - origin.x) / scale,
            y: (viewport.minY - origin.y) / scale,
            width: viewport.width / scale,
            height: viewport.height / scale
        )
        let visible = metrics.bands(intersecting: localViewport)
        let target: Range<Int>
        if visible.isEmpty {
            target = 0..<0
        } else {
            let lower = max(0, visible.lowerBound - overscanBands)
            let upper = min(metrics.bandCount, visible.upperBound + overscanBands)
            target = lower..<upper
        }

        let rangeChanged = target != mountedBands || visible != visibleBands
        visibleBands = visible
        if target != mountedBands {
            let old = mountedBands
            mountedBands = target
            for band in old where !target.contains(band) {
                if let tile = mountedLayers.removeValue(forKey: band) { recycleLayer(tile) }
                inFlightRenders.removeValue(forKey: band)?.operation.cancel()
                dirtyBands.remove(band)
            }
            for band in target where mountedLayers[band] == nil {
                let tile = spareLayers.popLast() ?? PhotoGridBandTileLayer()
                tile.contentsScale = metrics.effectiveScale
                tile.frame = metrics.pointFrame(forBand: band, scale: scale, origin: origin)
                tile.synchronousRender = { [weak self] in
                    self?.renderSynchronously(band: band)
                }
                if let entry = entries[band] {
                    tile.contents = entry.image
                    tile.isOpaque = entry.isOpaque
                    if needsRefresh(entry, forBand: band) {
                        scheduleRender(band: band, priority: visible.contains(band) ? .high : .normal)
                    }
                } else {
                    tile.contents = nil
                    tile.isOpaque = false
                    scheduleRender(band: band, priority: visible.contains(band) ? .high : .normal)
                }
                layer.addSublayer(tile)
                mountedLayers[band] = tile
            }
            evictDistantEntries()
        }

        if repositionLayers {
            // Only ~5–9 band layers exist per viewport; snapping shared horizontal edges
            // prevents inter-band subpixel seams at arbitrary zoom scales.
            for (band, tile) in mountedLayers {
                let frame = metrics.pointFrame(forBand: band, scale: scale, origin: origin)
                if tile.frame != frame { tile.frame = frame }
            }
        }

        if rangeChanged {
            pruneOffscreenFetches()
            if isFetchingEnabled { enqueueIncompleteMountedBands() }
        }
    }

    /// Pre-renders bands intersecting `viewport` without adding them on screen yet (called on pinch `.began`).
    func prewarm(viewport: CGRect, scale: CGFloat, origin: CGPoint) {
        guard metrics.isValid, !viewport.isEmpty, scale > 0 else { return }
        let localViewport = CGRect(
            x: (viewport.minX - origin.x) / scale,
            y: (viewport.minY - origin.y) / scale,
            width: viewport.width / scale,
            height: viewport.height / scale
        )
        let visible = metrics.bands(intersecting: localViewport)
        guard !visible.isEmpty else { return }
        let center = (visible.lowerBound + visible.upperBound - 1) / 2
        let ordered = visible.sorted { abs($0 - center) < abs($1 - center) }
        for band in ordered {
            if let entry = entries[band], !needsRefresh(entry, forBand: band) { continue }
            if inFlightRenders[band] != nil { continue }
            scheduleRender(band: band, priority: .normal)
        }
    }

    func exportTransfer() -> PhotoGridBandTransfer? {
        guard metrics.isValid, !entries.isEmpty else { return nil }
        return PhotoGridBandTransfer(metrics: metrics, entries: entries)
    }

    func anyLoadedImage() -> UIImage? {
        for band in visibleBands {
            if let entry = entries[band], entry.loadedCount > 0 {
                for item in metrics.itemRange(forBand: band) {
                    if let tile = thumbnail(at: item) { return tile }
                }
                return UIImage(cgImage: entry.image)
            }
        }
        if let entry = entries.values.first(where: { $0.loadedCount > 0 }) {
            return UIImage(cgImage: entry.image)
        }
        return fetchedLegacyImages.values.first
    }

    func thumbnail(at item: Int) -> UIImage? {
        if let legacy = fetchedLegacyImages[item] { return legacy }
        guard let source else { return nil }
        if let override = source.overrideImageAt(item) { return override }
        if let aid = source.assetIDAt(item) {
            return AssetImageLoader.shared.cachedOverviewThumbnail(id: aid, preferredPixel: metrics.thumbnailBucket)?.image
        }
        if let pid = source.photoIDAt(item) {
            return ImageLoader.shared.cachedThumbnail(for: pid, maxPixel: metrics.thumbnailBucket)
                ?? ImageLoader.shared.anyCachedThumbnail(for: pid)
        }
        return nil
    }

    /// Renders a tiny blurred color backdrop straight from the already-composited band bitmaps (< 0.1 ms).
    func makeBackdropImage(in viewport: CGRect) -> UIImage? {
        guard metrics.isValid, !viewport.isEmpty, !entries.isEmpty else { return nil }
        let size = CGSize(width: 32, height: 64)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let visible = metrics.bands(intersecting: viewport)
        let drawnBands = visible.filter { entries[$0] != nil }
        guard let fallbackBand = drawnBands.first ?? entries.keys.sorted().first,
              let fallback = entries[fallbackBand]?.image else { return nil }
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            cg.interpolationQuality = .low
            cg.setFillColor(UIColor.secondarySystemBackground.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            UIImage(cgImage: fallback).draw(in: CGRect(origin: .zero, size: size))
            for band in drawnBands {
                guard let image = entries[band]?.image else { continue }
                let bandFrame = metrics.pointFrame(forBand: band)
                let rect = CGRect(
                    x: (bandFrame.minX - viewport.minX) * size.width / viewport.width,
                    y: (bandFrame.minY - viewport.minY) * size.height / viewport.height,
                    width: bandFrame.width * size.width / viewport.width,
                    height: bandFrame.height * size.height / viewport.height
                )
                UIImage(cgImage: image).draw(in: rect)
            }
            cg.setFillColor(UIColor.secondarySystemBackground.withAlphaComponent(0.18).cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
        }
    }

    func seedAllVisible(with image: UIImage) {
        let range = mountedBands
        guard !range.isEmpty else { return }
        for band in range {
            inFlightRenders.removeValue(forKey: band)?.operation.cancel()
            dirtyBands.remove(band)
            for item in metrics.itemRange(forBand: band) {
                fetchedLegacyImages[item] = image
            }
            entries.removeValue(forKey: band)
            if let entry = renderSynchronously(band: band) {
                mountedLayers[band]?.contents = entry.image
                mountedLayers[band]?.isOpaque = entry.isOpaque
            }
        }
    }

    func hasMissingVisibleThumbnails() -> Bool {
        for band in visibleBands {
            guard let entry = entries[band], entry.loadedCount >= entry.validCount else { return true }
        }
        return false
    }

    func cancelWork() {
        cancelRenders()
        cancelFetches()
    }

    private func cancelRenders() {
        renderGeneration &+= 1
        flushTask?.cancel()
        flushTask = nil
        dirtyBands.removeAll()
        for pending in inFlightRenders.values { pending.operation.cancel() }
        inFlightRenders.removeAll()
    }

    private func cancelFetches() {
        resolveTask?.cancel()
        resolveTask = nil
        for task in inFlightFetches.values { task.cancel() }
        inFlightFetches.removeAll()
        pendingMissing.removeAll()
        pendingUpgrades.removeAll()
        pendingResolveAssetIDs.removeAll()
    }

    private func invalidateIncompleteBands() {
        for (band, entry) in entries where entry.loadedCount < entry.validCount {
            if mountedBands.contains(band) { dirtyBands.insert(band) }
            else { entries.removeValue(forKey: band) }
        }
        if !dirtyBands.isEmpty { scheduleDirtyFlush() }
    }

    private func needsRefresh(_ entry: PhotoGridBandTransfer.Entry, forBand band: Int) -> Bool {
        if entry.selectionDigest != selectionDigest(forBand: band) { return true }
        if entry.loadedCount < entry.validCount && entry.hasPlaceholderFill != fillsMissingPlaceholders {
            return true
        }
        return false
    }

    private func selectionDigest(forBand band: Int) -> Int {
        guard let source, source.isEditing, source.hasSelection else { return 0 }
        var hasher = Hasher()
        var any = false
        for item in metrics.itemRange(forBand: band) where source.isSelectedAt(item) {
            hasher.combine(item)
            any = true
        }
        return any ? hasher.finalize() : 0
    }

    private func makeRenderJob(forBand band: Int) -> PhotoGridBandRenderer.Job? {
        guard let source, band >= 0, band < metrics.bandCount else { return nil }
        let rows = metrics.rowRange(forBand: band)
        let columns = metrics.columns
        let slotCount = rows.count * columns
        guard slotCount > 0 else { return nil }

        var assetIDs = [String?](repeating: nil, count: slotCount)
        var localImages = [UIImage?](repeating: nil, count: slotCount)
        var hasLocalExact: [Bool]?
        var selected: [Bool]?
        var selectedHasher = Hasher()
        var anySelected = false
        var validCount = 0
        let checkSelection = source.isEditing && source.hasSelection
        let bucket = metrics.thumbnailBucket
        let localLoader = ImageLoader.shared
        let leading = metrics.leadingSlots
        let count = metrics.count

        for row in rows {
            let localRowOffset = (row - rows.lowerBound) * columns
            for col in 0..<columns {
                let item = row * columns + col - leading
                guard item >= 0, item < count else { continue }
                validCount += 1
                let slot = localRowOffset + col

                if let override = fetchedLegacyImages[item] ?? source.overrideImageAt(item) {
                    localImages[slot] = override
                } else if let aid = source.assetIDAt(item) {
                    // Deferred to background thread inside PhotoGridBandRenderer.render(_:).
                    assetIDs[slot] = aid
                } else if let pid = source.photoIDAt(item) {
                    if let hit = localLoader.cachedThumbnail(for: pid, maxPixel: bucket) {
                        localImages[slot] = hit
                    } else if let any = localLoader.anyCachedThumbnail(for: pid) {
                        localImages[slot] = any
                        if hasLocalExact == nil { hasLocalExact = [Bool](repeating: true, count: slotCount) }
                        hasLocalExact?[slot] = false
                    }
                }

                if checkSelection, source.isSelectedAt(item) {
                    if selected == nil { selected = [Bool](repeating: false, count: slotCount) }
                    selected?[slot] = true
                    selectedHasher.combine(item)
                    anySelected = true
                }
            }
        }

        let placeholder: PhotoGridBandRenderer.RGBA? = fillsMissingPlaceholders
            ? PhotoGridBandRenderer.RGBA(UIColor.secondarySystemFill.resolvedColor(with: traitCollection))
            : nil

        return PhotoGridBandRenderer.Job(
            metrics: metrics,
            band: band,
            assetIDs: assetIDs,
            localImages: localImages,
            hasLocalExact: hasLocalExact,
            selected: selected,
            validCount: validCount,
            selectionDigest: anySelected ? selectedHasher.finalize() : 0,
            placeholder: placeholder,
            checkmark: anySelected ? PhotoGridBandRenderer.checkmarkBadge : nil,
            isRTL: effectiveUserInterfaceLayoutDirection == .rightToLeft
        )
    }

    private func renderSynchronously(band: Int) -> PhotoGridBandTransfer.Entry? {
        if let existing = entries[band], !needsRefresh(existing, forBand: band) { return existing }
        guard let job = makeRenderJob(forBand: band) else { return nil }
        let output = PhotoGridBandRenderer.render(job)
        if let first = output.firstImage, let callback = onFirstImageLoaded {
            onFirstImageLoaded = nil
            callback(first)
        }
        if let entry = output.entry { entries[band] = entry }
        return output.entry
    }

    private func scheduleRender(band: Int, priority: Operation.QueuePriority) {
        guard let job = makeRenderJob(forBand: band) else { return }
        inFlightRenders.removeValue(forKey: band)?.operation.cancel()
        renderGeneration &+= 1
        let generation = renderGeneration
        let op = BlockOperation()
        op.queuePriority = priority
        op.qualityOfService = .userInitiated
        op.addExecutionBlock { [weak self, weak op] in
            guard op?.isCancelled == false else { return }
            let output = autoreleasepool { PhotoGridBandRenderer.render(job) }
            guard op?.isCancelled == false else { return }
            DispatchQueue.main.async {
                guard let self, self.inFlightRenders[band]?.generation == generation,
                      self.metrics == job.metrics else { return }
                self.inFlightRenders[band] = nil
                if let first = output.firstImage, let callback = self.onFirstImageLoaded {
                    self.onFirstImageLoaded = nil
                    callback(first)
                }
                if let entry = output.entry {
                    self.entries[band] = entry
                    if let tile = self.mountedLayers[band] {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        tile.contents = entry.image
                        tile.isOpaque = entry.isOpaque
                        CATransaction.commit()
                    }
                    self.evictDistantEntries()
                }
                if self.isFetchingEnabled, self.mountedBands.contains(band) {
                    self.enqueueDiscoveredFetches(output, isOnscreen: self.visibleBands.contains(band))
                }
            }
        }
        inFlightRenders[band] = (generation, op)
        PhotoGridBandRenderer.queue.addOperation(op)
    }

    private func scheduleDirtyFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            guard (try? await Task.sleep(nanoseconds: Self.flushDelayNanoseconds)) != nil,
                  let self else { return }
            self.flushTask = nil
            self.flushDirtyBandsImmediately()
        }
    }

    private func flushDirtyBandsImmediately() {
        flushTask?.cancel()
        flushTask = nil
        guard !dirtyBands.isEmpty else { return }
        let bands = dirtyBands
        dirtyBands.removeAll()
        let center = visibleBands.isEmpty ? 0 : (visibleBands.lowerBound + visibleBands.upperBound - 1) / 2
        for band in bands.sorted(by: { abs($0 - center) < abs($1 - center) }) where mountedBands.contains(band) {
            scheduleRender(band: band, priority: visibleBands.contains(band) ? .high : .normal)
        }
    }

    private func pruneOffscreenFetches() {
        guard !mountedBands.isEmpty else {
            cancelFetches()
            return
        }
        let lower = metrics.itemRange(forBand: mountedBands.lowerBound).lowerBound
        let upper = metrics.itemRange(forBand: mountedBands.upperBound - 1).upperBound
        let activeItems = lower..<upper
        for item in Array(inFlightFetches.keys) where !activeItems.contains(item) {
            inFlightFetches.removeValue(forKey: item)?.cancel()
            queuedOrAttempted.remove(item)
            upgradedOrAttempted.remove(item)
        }
    }

    /// Re-schedules background render discovery for mounted transferred/cached bands that still have missing/low-res tiles.
    private func enqueueIncompleteMountedBands() {
        for band in mountedBands where inFlightRenders[band] == nil {
            if let entry = entries[band], entry.exactCount >= entry.validCount { continue }
            let items = metrics.itemRange(forBand: band)
            let hasUnattempted = items.contains { !queuedOrAttempted.contains($0) && inFlightFetches[$0] == nil }
            let hasUnupgraded = (entries[band].map { $0.exactCount < $0.validCount } ?? false)
                && items.contains { !upgradedOrAttempted.contains($0) && inFlightFetches[$0] == nil }
            if hasUnattempted || hasUnupgraded {
                scheduleRender(band: band, priority: visibleBands.contains(band) ? .high : .normal)
            }
        }
    }

    private func enqueueDiscoveredFetches(_ output: PhotoGridBandRenderer.Output, isOnscreen: Bool) {
        let newMissing = output.missingItems.filter { !queuedOrAttempted.contains($0) && inFlightFetches[$0] == nil }
        let newUpgrades = output.upgradeItems.filter { !upgradedOrAttempted.contains($0) && inFlightFetches[$0] == nil }
        guard !newMissing.isEmpty || !newUpgrades.isEmpty else { return }

        if isOnscreen {
            if !newMissing.isEmpty { pendingMissing = (newMissing + pendingMissing)[...] }
            if !newUpgrades.isEmpty { pendingUpgrades = (newUpgrades + pendingUpgrades)[...] }
        } else {
            if !newMissing.isEmpty { pendingMissing.append(contentsOf: newMissing) }
            if !newUpgrades.isEmpty { pendingUpgrades.append(contentsOf: newUpgrades) }
        }

        if !output.missingAssetIDs.isEmpty {
            pendingResolveAssetIDs.append(contentsOf: output.missingAssetIDs)
        }
        if !output.upgradeAssetIDs.isEmpty {
            pendingResolveAssetIDs.append(contentsOf: output.upgradeAssetIDs)
        }

        if !pendingResolveAssetIDs.isEmpty {
            startNextAssetResolveBatch()
        } else {
            pumpFetches()
        }
    }

    private func startNextAssetResolveBatch() {
        guard resolveTask == nil, !pendingResolveAssetIDs.isEmpty, isFetchingEnabled else { return }
        let batch = Array(pendingResolveAssetIDs.prefix(512))
        let bucket = metrics.thumbnailBucket
        pendingResolveAssetIDs.removeFirst(min(512, pendingResolveAssetIDs.count))
        resolveTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            await AssetImageLoader.shared.resolveAssets(ids: batch, skippingOverviewBucket: bucket)
            guard let self, !Task.isCancelled else { return }
            self.resolveTask = nil
            self.pumpFetches()
            if !self.pendingResolveAssetIDs.isEmpty {
                self.startNextAssetResolveBatch()
            }
        }
    }

    private func pumpFetches() {
        guard isFetchingEnabled, let source else { return }
        let bucket = metrics.thumbnailBucket
        let activeMetrics = metrics

        while inFlightFetches.count < Self.maxConcurrentFetches {
            let item: Int
            let isUpgrade: Bool
            if let next = pendingMissing.popFirst() {
                item = next
                isUpgrade = false
                if queuedOrAttempted.contains(item) || inFlightFetches[item] != nil { continue }
                queuedOrAttempted.insert(item)
            } else if let next = pendingUpgrades.popFirst() {
                item = next
                isUpgrade = true
                if upgradedOrAttempted.contains(item) || inFlightFetches[item] != nil { continue }
                upgradedOrAttempted.insert(item)
            } else {
                break
            }

            let band = activeMetrics.bandIndex(forItem: item)
            guard mountedBands.contains(band) else { continue }

            if let aid = source.assetIDAt(item) {
                inFlightFetches[item] = Task(priority: isUpgrade ? .utility : .userInitiated) { @MainActor [weak self] in
                    let image = await AssetImageLoader.shared.overviewThumbnail(id: aid, maxPixel: bucket)
                    guard let self, !Task.isCancelled, self.metrics == activeMetrics else { return }
                    self.inFlightFetches[item] = nil
                    if let image {
                        if let callback = self.onFirstImageLoaded {
                            self.onFirstImageLoaded = nil
                            callback(image)
                        }
                        if self.mountedBands.contains(band) {
                            self.dirtyBands.insert(band)
                            self.scheduleDirtyFlush()
                        } else {
                            self.entries.removeValue(forKey: band)
                        }
                    }
                    self.pumpFetches()
                }
            } else if let photo = source.photoAt(item) {
                inFlightFetches[item] = Task(priority: isUpgrade ? .utility : .userInitiated) { @MainActor [weak self] in
                    let image = await PhotoImage.thumbnail(for: photo, maxPixel: bucket)
                    guard let self, !Task.isCancelled, self.metrics == activeMetrics else { return }
                    self.inFlightFetches[item] = nil
                    if let image {
                        self.fetchedLegacyImages[item] = image
                        if let callback = self.onFirstImageLoaded {
                            self.onFirstImageLoaded = nil
                            callback(image)
                        }
                        if self.mountedBands.contains(band) {
                            self.dirtyBands.insert(band)
                            self.scheduleDirtyFlush()
                        } else {
                            self.entries.removeValue(forKey: band)
                        }
                    }
                    self.pumpFetches()
                }
            }
        }
    }

    private func evictDistantEntries() {
        guard entries.count > Self.maxCachedBands else { return }
        let center = visibleBands.isEmpty ? 0 : (visibleBands.lowerBound + visibleBands.upperBound - 1) / 2
        let candidates = entries.keys.filter { !mountedBands.contains($0) }
            .sorted { abs($0 - center) > abs($1 - center) }
        var toRemove = entries.count - Self.maxCachedBands
        for band in candidates where toRemove > 0 {
            entries.removeValue(forKey: band)
            toRemove -= 1
        }
    }

    private func recycleLayer(_ tile: PhotoGridBandTileLayer) {
        tile.removeFromSuperlayer()
        tile.contents = nil
        tile.synchronousRender = nil
        if spareLayers.count < 16 { spareLayers.append(tile) }
    }
}
