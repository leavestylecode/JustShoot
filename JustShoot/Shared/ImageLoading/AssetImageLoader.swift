import CryptoKit
import os
import Photos
import UIKit

/// PhotoKit handles size caching and iCloud fetches. The small memory cache also supplies
/// synchronous first-frame placeholders when cells are reused.
final class AssetImageLoader: @unchecked Sendable {
    static let shared = AssetImageLoader()
    private let manager = PHCachingImageManager()
    private let localImages = SharedImageRequests()
    private let versions = OSAllocatedUnfairLock(initialState: [String: UInt64]())
    private let cache = NSCache<NSString, UIImage>()
    private let gridThumbnails = NSCache<NSString, UIImage>()
    private let gridAssets = NSCache<NSString, PHAsset>()
    private let previews = NSCache<NSString, UIImage>()
    private let previewGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let overviewDisk = OverviewThumbnailDiskCache()

    private init() {
        cache.countLimit = 360
        let mem = Int(ProcessInfo.processInfo.physicalMemory)
        cache.totalCostLimit = min(128 * 1024 * 1024, mem / 32)
        // Overview densities store true square-cropped opaque micro-thumbnails
        // (48×48 ≈ 9 KB, 96×96 ≈ 36 KB), so thousands stay resident without thrashing.
        gridThumbnails.countLimit = 8_192
        gridThumbnails.totalCostLimit = min(64 * 1024 * 1024, mem / 64)
        gridAssets.countLimit = 20_000
        previews.countLimit = 3
        previews.totalCostLimit = min(64 * 1024 * 1024, mem / 64)
    }

    private func cost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 4096 }
        return max(cg.bytesPerRow * cg.height, 4096)
    }

    func asset(id: String) -> PHAsset? {
        if let cached = gridAssets.object(forKey: id as NSString) { return cached }
        guard let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        gridAssets.setObject(fetched, forKey: id as NSString)
        return fetched
    }

    @concurrent func resolveAssets(ids: [String], skippingOverviewBucket: Int? = nil) async {
        guard !ids.isEmpty, !Task.isCancelled else { return }
        var missing: [String] = []
        missing.reserveCapacity(ids.count)
        for id in ids where gridAssets.object(forKey: id as NSString) == nil {
            if let bucket = skippingOverviewBucket, overviewDisk.contains(id: id, bucket: bucket) {
                continue
            }
            missing.append(id)
        }
        guard !missing.isEmpty, !Task.isCancelled else { return }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: missing, options: nil)
        fetch.enumerateObjects { asset, _, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }
            self.gridAssets.setObject(asset, forKey: asset.localIdentifier as NSString)
        }
    }

    private func version(for id: String) -> UInt64 {
        versions.withLock { $0.isEmpty ? 0 : ($0[id] ?? 0) }
    }

    private func cacheKey(id: String, version: UInt64, maxPixel: Int) -> NSString {
        "\(id)_\(version)_\(maxPixel)" as NSString
    }

    private func overviewKey(id: String, version: UInt64, maxPixel: Int) -> NSString {
        "sq_\(id)_\(version)_\(maxPixel)" as NSString
    }

    private func cacheKey(id: String, maxPixel: Int) -> NSString {
        cacheKey(id: id, version: version(for: id), maxPixel: maxPixel)
    }

    func invalidate(id: String) {
        versions.withLock { $0[id, default: 0] += 1 }
        gridAssets.removeObject(forKey: id as NSString)
        overviewDisk.remove(id: id)
    }

    func pruneOverviewDiskCache(keepingAssetIDs ids: Set<String>) {
        overviewDisk.prune(keepingIDs: ids)
    }

    /// 同步查内存缓存（不发起请求）。命中即零延迟。
    func cachedThumbnail(id: String, maxPixel: Int) -> UIImage? {
        cache.object(forKey: cacheKey(id: id, maxPixel: maxPixel))
    }

    static let fastGridMaxPixel = 160
    static let overviewBuckets = [48, 96, 160]

    static func overviewPixelBucket(for maxPixel: Int) -> Int {
        overviewBuckets.first { $0 >= maxPixel } ?? fastGridMaxPixel
    }

    func cachedGridThumbnail(id: String, maxPixel: Int) -> UIImage? {
        gridThumbnails.object(forKey: cacheKey(id: id, maxPixel: maxPixel))
    }

    /// Synchronous single-lock lookup for an overview square tile (`48`/`96`/`160`),
    /// returning both the best available image and whether it satisfies `preferredPixel`.
    func cachedOverviewThumbnail(id: String, preferredPixel: Int) -> (image: UIImage, isExactOrLarger: Bool)? {
        let bucket = Self.overviewPixelBucket(for: preferredPixel)
        let ver = version(for: id)
        if let exact = gridThumbnails.object(forKey: overviewKey(id: id, version: ver, maxPixel: bucket)) {
            return (exact, true)
        }
        for size in Self.overviewBuckets where size > bucket {
            if let larger = gridThumbnails.object(forKey: overviewKey(id: id, version: ver, maxPixel: size)) {
                return (larger, true)
            }
        }
        for size in Self.overviewBuckets.reversed() where size < bucket {
            if let smaller = gridThumbnails.object(forKey: overviewKey(id: id, version: ver, maxPixel: size)) {
                return (smaller, false)
            }
        }
        for size in [320, 512, 256, 384, 160, 96] {
            if let regular = cache.object(forKey: cacheKey(id: id, version: ver, maxPixel: size)) {
                return (regular, size >= bucket)
            }
        }
        return nil
    }

    /// Synchronous single-lock lookup across cached thumbnail sizes for browsing zoom tiles.
    func cachedAnyThumbnail(id: String, preferredPixel: Int, fallbackPixel: Int) -> UIImage? {
        let ver = version(for: id)
        if let exact = cache.object(forKey: cacheKey(id: id, version: ver, maxPixel: preferredPixel)) {
            return exact
        }
        if fallbackPixel != preferredPixel,
           let base = cache.object(forKey: cacheKey(id: id, version: ver, maxPixel: fallbackPixel)) {
            return base
        }
        for size in [512, 384, 320, 256, 160, 96] where size != preferredPixel && size != fallbackPixel {
            if let hit = cache.object(forKey: cacheKey(id: id, version: ver, maxPixel: size)) {
                return hit
            }
        }
        let overviewBucket = Self.overviewPixelBucket(for: min(preferredPixel, Self.fastGridMaxPixel))
        if let hit = gridThumbnails.object(forKey: overviewKey(id: id, version: ver, maxPixel: overviewBucket)) {
            return hit
        }
        for size in Self.overviewBuckets.reversed() where size != overviewBucket {
            if let hit = gridThumbnails.object(forKey: overviewKey(id: id, version: ver, maxPixel: size)) {
                return hit
            }
        }
        return gridThumbnails.object(forKey: cacheKey(id: id, version: ver, maxPixel: preferredPixel))
    }

    /// Fetches a compact, pre-decoded, opaque square-cropped thumbnail for dense overview bands.
    @concurrent func overviewThumbnail(id: String, maxPixel: Int) async -> UIImage? {
        let bucket = Self.overviewPixelBucket(for: maxPixel)
        let ver = version(for: id)
        let key = overviewKey(id: id, version: ver, maxPixel: bucket)
        if let cached = gridThumbnails.object(forKey: key) { return cached }
        guard !Task.isCancelled else { return nil }
        // Fast path: downsample an already-resident larger cache entry without hitting PhotoKit.
        for size in [160, 256, 320, 384, 512] {
            if let existing = cache.object(forKey: cacheKey(id: id, version: ver, maxPixel: size)),
               let cropped = Self.makeOpaqueSquare(existing, side: bucket) {
                gridThumbnails.setObject(cropped, forKey: key, cost: cost(cropped))
                persistOverview(cropped, id: id, bucket: bucket, expectedVersion: ver)
                return cropped
            }
        }
        if ver == 0, let fromDisk = overviewDisk.load(id: id, bucket: bucket),
           let normalized = Self.makeOpaqueSquare(fromDisk, side: bucket) {
            gridThumbnails.setObject(normalized, forKey: key, cost: cost(normalized))
            return normalized
        }
        guard let asset = asset(id: id), !Task.isCancelled else { return nil }
        let raw: UIImage?
        if ver > 0 {
            raw = await localStill(for: asset, maxPixel: max(bucket * 2, 160), revision: ver)
        } else {
            let size = CGSize(width: bucket, height: bucket)
            let manager = manager
            let primary = await PhotoKitImageRequest.perform(span: nil, timeout: 2, acceptsDegradedResult: true,
                fastQueue: true, cancel: { manager.cancelImageRequest($0) }) { handler in
                    manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFill,
                                         options: Self.preheatOptions(fastGrid: true), resultHandler: handler)
                }
            if let primary {
                raw = primary
            } else if !Task.isCancelled {
                raw = await PhotoKitImageRequest.perform(span: nil, timeout: 4, acceptsDegradedResult: true,
                    fastQueue: true, cancel: { manager.cancelImageRequest($0) }) { handler in
                        let options = PHImageRequestOptions()
                        options.deliveryMode = .fastFormat
                        options.resizeMode = .fast
                        options.isNetworkAccessAllowed = true
                        return manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFill,
                                                    options: options, resultHandler: handler)
                    }
            } else {
                raw = nil
            }
        }
        guard let raw, !Task.isCancelled else { return nil }
        let compact = Self.makeOpaqueSquare(raw, side: bucket) ?? raw
        gridThumbnails.setObject(compact, forKey: key, cost: cost(compact))
        persistOverview(compact, id: id, bucket: bucket, expectedVersion: ver)
        return compact
    }

    private func persistOverview(_ image: UIImage, id: String, bucket: Int, expectedVersion: UInt64) {
        guard OverviewThumbnailDiskCache.supportedBuckets.contains(bucket) else { return }
        overviewDisk.save(image, id: id, bucket: bucket) { [weak self] in
            self?.version(for: id) == expectedVersion
        }
    }

    static func makeOpaqueSquare(_ image: UIImage, side: Int) -> UIImage? {
        guard side > 0, let cg = image.cgImage else { return nil }
        let srcW = cg.width
        let srcH = cg.height
        guard srcW > 0, srcH > 0 else { return nil }
        let colorSpace = Self.overviewColorSpace
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.interpolationQuality = .low
        let orientation = image.imageOrientation
        if orientation == .up {
            let cropSide = min(srcW, srcH)
            let cropRect = CGRect(x: (srcW - cropSide) / 2, y: (srcH - cropSide) / 2,
                                  width: cropSide, height: cropSide)
            let source = (srcW == srcH) ? cg : (cg.cropping(to: cropRect) ?? cg)
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
        } else {
            // Respect non-up UIImage orientation via aspectFill draw in oriented coordinates.
            let target = CGFloat(side)
            let size = image.size
            guard size.width > 0, size.height > 0 else { return nil }
            let scale = max(target / size.width, target / size.height)
            let drawW = size.width * scale
            let drawH = size.height * scale
            let drawRect = CGRect(x: (target - drawW) * 0.5, y: (target - drawH) * 0.5,
                                  width: drawW, height: drawH)
            UIGraphicsPushContext(ctx)
            ctx.translateBy(x: 0, y: target)
            ctx.scaleBy(x: 1, y: -1)
            image.draw(in: drawRect)
            UIGraphicsPopContext()
        }
        guard let output = ctx.makeImage() else { return nil }
        return UIImage(cgImage: output, scale: 1, orientation: .up)
    }

    static let overviewColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    @concurrent func gridThumbnail(id: String, maxPixel: Int) async -> UIImage? {
        let key = cacheKey(id: id, maxPixel: maxPixel)
        if let cached = gridThumbnails.object(forKey: key) { return cached }
        // Edited assets use the current rendered file in the regular path.
        guard version(for: id) == 0, !Task.isCancelled,
              let asset = asset(id: id) else { return nil }
        let size = CGSize(width: maxPixel, height: maxPixel)
        let manager = manager
        let image = await PhotoKitImageRequest.perform(span: nil, timeout: 2, acceptsDegradedResult: true,
            cancel: { manager.cancelImageRequest($0) }) { handler in
                manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFit,
                                     options: Self.preheatOptions(fastGrid: true), resultHandler: handler)
            }
        if let image, !Task.isCancelled { gridThumbnails.setObject(image, forKey: key, cost: cost(image)) }
        return image
    }

    /// Keep the entire composition in the thumbnail. The grid crops it for display
    /// and the viewer can reveal its edges before the full preview arrives.
    func thumbnail(id: String, maxPixel: Int, trace: DiagnosticTrace? = nil,
                   onDegraded: (@Sendable (UIImage) -> Void)? = nil) async -> UIImage? {
        let key = cacheKey(id: id, maxPixel: maxPixel)
        if let cached = cache.object(forKey: key) { return cached }
        let img = await requestImage(id: id, targetSize: CGSize(width: maxPixel, height: maxPixel),
                                     contentMode: .aspectFit, resize: .fast, trace: trace, kind: "thumbnail",
                                     onDegraded: onDegraded)
        if let img, !Task.isCancelled { cache.setObject(img, forKey: key, cost: cost(img)) }
        return img
    }

    /// async 单发大图预览。aspectFit + exact 精确缩放。
    func preview(id: String, maxPixel: Int, trace: DiagnosticTrace? = nil) async -> UIImage? {
        let key = cacheKey(id: id, maxPixel: maxPixel) as String
        let generation = previewGeneration.withLock { $0 }
        if let image = previews.object(forKey: key as NSString) { return image }
        let image = await requestImage(id: id, targetSize: CGSize(width: maxPixel, height: maxPixel),
                           contentMode: .aspectFit, resize: .exact, trace: trace, kind: "preview")
        if let image, !Task.isCancelled {
            previewGeneration.withLock {
                if $0 == generation { previews.setObject(image, forKey: key as NSString, cost: cost(image)) }
            }
        }
        return image
    }

    func cachedPreview(id: String, maxPixel: Int) -> UIImage? {
        previews.object(forKey: cacheKey(id: id, maxPixel: maxPixel))
    }

    func clearPreviewCache() {
        previewGeneration.withLock {
            $0 &+= 1
            previews.removeAllObjects()
        }
    }

    private func requestImage(id: String, targetSize: CGSize, contentMode: PHImageContentMode,
                              resize: PHImageRequestOptionsResizeMode, trace: DiagnosticTrace?, kind: String,
                              onDegraded: (@Sendable (UIImage) -> Void)? = nil) async -> UIImage? {
        let request = trace?.span("photo_asset_request", "kind=\(kind) max_pixel=\(Int(max(targetSize.width, targetSize.height)))")
        guard !Task.isCancelled else { request?.end("cancelled"); return nil }
        guard let asset = asset(id: id) else {
            request?.end("missing_asset", "authorization=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)")
            return nil
        }
        // PhotoKit's display derivatives can still contain the previous edit after
        // performChanges completes. Read a locally edited still at the requested size.
        let revision = versions.withLock { $0[id] }
        let size = Int(max(targetSize.width, targetSize.height))
        if let revision, let image = await localStill(for: asset, maxPixel: size, revision: revision) {
            request?.end("edited_file")
            return image
        }
        guard !Task.isCancelled else { request?.end("cancelled"); return nil }
        let manager = manager
        return await PhotoKitImageRequest.display(primary: {
            await PhotoKitImageRequest.perform(span: request, onDegraded: onDegraded,
                cancel: { manager.cancelImageRequest($0) }) { handler in
                let options = PHImageRequestOptions()
                options.deliveryMode = onDegraded == nil ? .highQualityFormat : .opportunistic
                options.resizeMode = resize
                options.isNetworkAccessAllowed = true
                return manager.requestImage(for: asset, targetSize: targetSize, contentMode: contentMode,
                                            options: options, resultHandler: handler)
            }
        }, localStill: {
            guard revision == nil else { return nil }
            let recovery = (trace ?? DiagnosticTrace()).span("photo_asset_local_recovery", "kind=\(kind) max_pixel=\(size)")
            let image = await self.localStill(for: asset, maxPixel: size)
            recovery.end(Task.isCancelled ? "cancelled" : image == nil ? "unavailable" : "ok")
            return image
        })
    }

    func localStill(for asset: PHAsset, maxPixel: Int, revision: UInt64 = 0) async -> UIImage? {
        guard !Task.isCancelled,
              let input = try? await DeferredPhotoEditingRequest.input(for: asset, networkAccessAllowed: false,
                                                                       timeout: .seconds(3)) else { return nil }
        let source = DeferredEditingInput(value: input)
        let key = "\(asset.localIdentifier)_\(revision)_\(maxPixel)"
        return await localImages.image(for: key) {
            // With no supported adjustment, PhotoKit supplies the current rendered still.
            // Downsample the file on the shared worker without loading the full image into memory.
            guard let url = source.value.fullSizeImageURL,
                  let file = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let pixels = ImageLoader.downsample(file, maxPixel: maxPixel,
                                                     displayOrientation: source.value.fullSizeImageOrientation)
            else { return nil }
            return UIImage(cgImage: pixels)
        }
    }

    /// 加载 PHLivePhoto（详情页长按播放用）。targetSize 给屏幕尺寸即可；PHImageManager 自带缓存 +
    /// iCloud 回源。静态占位不结束请求；等待完整动态资源，退出页面时可以取消。
    func livePhoto(id: String, targetSize: CGSize, trace: DiagnosticTrace? = nil) async -> PHLivePhoto? {
        let request = trace?.span("photo_asset_request", "kind=live")
        guard !Task.isCancelled else { request?.end("cancelled"); return nil }
        guard let asset = asset(id: id) else { request?.end("missing_asset"); return nil }
        let manager = manager
        return await PhotoKitImageRequest.perform(span: request, cancel: { manager.cancelImageRequest($0) }) { handler in
            let options = PHLivePhotoRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            return manager.requestLivePhoto(for: asset, targetSize: targetSize, contentMode: .aspectFit,
                                            options: options, resultHandler: handler)
        }
    }

    /// 原始字节（用于 EXIF 解析）。
    func imageData(id: String, trace: DiagnosticTrace? = nil, original: Bool = false, timeout: TimeInterval = 12) async -> Data? {
        let request = trace?.span("photo_asset_request", "kind=original")
        guard !Task.isCancelled else { request?.end("cancelled"); return nil }
        guard let asset = asset(id: id) else { request?.end("missing_asset"); return nil }
        let manager = manager
        return await PhotoKitImageRequest.perform(span: request, timeout: timeout,
            cancel: { manager.cancelImageRequest($0) }) { handler in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            if original { options.version = .original }
            return manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                handler(data, info)
            }
        }
    }

    /// Retain the fetched assets so cancellation never has to query the library again.
    struct Preheat: Sendable {
        let stop: @Sendable () -> Void
    }

    @concurrent func startCaching(ids: [String], maxPixel: Int, fastGrid: Bool = false,
                                  aspectFill: Bool = false) async -> Preheat? {
        guard !ids.isEmpty, !Task.isCancelled else { return nil }
        let fetch = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        let assets = fetch.objects(at: IndexSet(integersIn: 0..<fetch.count))
        guard !assets.isEmpty, !Task.isCancelled else { return nil }
        for asset in assets { gridAssets.setObject(asset, forKey: asset.localIdentifier as NSString) }
        let size = CGSize(width: maxPixel, height: maxPixel)
        let mode: PHImageContentMode = aspectFill ? .aspectFill : .aspectFit
        manager.startCachingImages(for: assets, targetSize: size, contentMode: mode,
                                   options: Self.preheatOptions(fastGrid: fastGrid))
        return Preheat { [manager] in
            DispatchQueue.global(qos: .utility).async {
                manager.stopCachingImages(for: assets, targetSize: size, contentMode: mode,
                                          options: Self.preheatOptions(fastGrid: fastGrid))
            }
        }
    }

    private static func preheatOptions(fastGrid: Bool) -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = fastGrid ? .fastFormat : .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = !fastGrid
        return options
    }

    func clearCache() {
        cache.removeAllObjects()
        gridThumbnails.removeAllObjects()
        gridAssets.removeAllObjects()
        clearPreviewCache()
        manager.stopCachingImagesForAllAssets()
    }
}

/// Compact JPEG disk cache for 48×48 / 96×96 overview micro-thumbnails (~1–3 KB each),
/// avoiding PhotoKit XPC round-trips on cold launch or after memory pressure.
final class OverviewThumbnailDiskCache: @unchecked Sendable {
    static let supportedBuckets = [48, 96]

    private let directoryOverride: URL?
    private let writeQueue = DispatchQueue(label: "com.justshoot.overview-disk-cache", qos: .utility)
    private let directoryReady = OSAllocatedUnfairLock(initialState: false)

    init(directory: URL? = nil) {
        directoryOverride = directory
    }

    static func stem(for id: String) -> String {
        let digest = SHA256.hash(data: Data(id.utf8))
        var result = String()
        result.reserveCapacity(32)
        for byte in digest.prefix(16) {
            let hi = byte >> 4
            let lo = byte & 0x0F
            result.append(Character(UnicodeScalar(hi < 10 ? 48 + hi : 87 + hi)))
            result.append(Character(UnicodeScalar(lo < 10 ? 48 + lo : 87 + lo)))
        }
        return result
    }

    private func directoryURL() -> URL? {
        if let directoryOverride { return directoryOverride }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("OverviewThumbs", isDirectory: true)
    }

    private func fileURL(id: String, bucket: Int) -> URL? {
        directoryURL()?.appendingPathComponent("\(Self.stem(for: id))_\(bucket).jpg")
    }

    func contains(id: String, bucket: Int) -> Bool {
        guard Self.supportedBuckets.contains(bucket), let url = fileURL(id: id, bucket: bucket) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func load(id: String, bucket: Int) -> UIImage? {
        guard Self.supportedBuckets.contains(bucket),
              let url = fileURL(id: id, bucket: bucket),
              let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    func save(_ image: UIImage, id: String, bucket: Int, isCurrent: @escaping @Sendable () -> Bool = { true }) {
        guard Self.supportedBuckets.contains(bucket),
              let dir = directoryURL(),
              let url = fileURL(id: id, bucket: bucket) else { return }
        let quality: CGFloat = bucket <= 48 ? 0.72 : 0.76
        writeQueue.async { [self] in
            guard isCurrent() else { return }
            if !directoryReady.withLock({ $0 }) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                directoryReady.withLock { $0 = true }
            }
            guard isCurrent(), let jpeg = image.jpegData(compressionQuality: quality) else { return }
            try? jpeg.write(to: url, options: .atomic)
        }
    }

    func remove(id: String) {
        let urls = Self.supportedBuckets.compactMap { fileURL(id: id, bucket: $0) }
        guard !urls.isEmpty else { return }
        writeQueue.async {
            let fm = FileManager.default
            for url in urls { try? fm.removeItem(at: url) }
        }
    }

    func flushForTesting() {
        writeQueue.sync {}
    }

    @discardableResult
    func prune(keepingIDs ids: Set<String>) -> Int {
        guard let dir = directoryURL(),
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        let valid = Set(ids.map(Self.stem(for:)))
        let fm = FileManager.default
        var removed = 0
        for file in files {
            guard let stem = file.split(separator: "_").first, !valid.contains(String(stem)) else { continue }
            if (try? fm.removeItem(at: dir.appendingPathComponent(file))) != nil {
                removed += 1
            }
        }
        if removed > 0 {
            Log.gallery.info("orphan_overview_disk_cache_pruned count=\(removed)")
        }
        return removed
    }
}
