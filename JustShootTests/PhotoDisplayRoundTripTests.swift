import XCTest
import Photos
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import SwiftData
@testable import JustShoot

/// 复现真机「拍完 → 相册查看全黑」的全链路集成测试。
///
/// 用与真机完全相同的渲染管线(色温响应 kernel + 线性域光学 + 颗粒 → 10-bit HEIC,5712×4284)
/// 产出字节，走 PhotoLibrary.save → PHAsset.fetchAssets(withLocalIdentifiers:) →
/// PHImageManager 预览请求，断言每一环。任何一环失败即定位真机黑屏的层级。
final class PhotoDisplayRoundTripTests: XCTestCase {

    @MainActor
    func testFirstPhotosOriginalAlreadyContainsTheCapturedFilm() async throws {
        try ensurePhotoLibraryAuthorized()
        let context = CIContext()
        let image = CIImage(color: CIColor(red: 0.85, green: 0.2, blue: 0.12))
            .cropped(to: CGRect(x: 0, y: 0, width: 96, height: 72))
        let source = try XCTUnwrap(context.jpegRepresentation(of: image, colorSpace: FilmImagePipeline.colorSpace))
        let film = FilmSource.preset(.kodakTriX400)
        let lut = try FilmProcessor.shared.loadLUT(source: film)
        let recipe = CaptureRecipe(id: UUID(), captureDate: Date(), filterName: film.id, displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: film.captureRenderProfile, grainSeed: 1, location: nil,
            lutDimension: lut.dimension, chromaticSceneCCT: nil, photoDisplayTime: nil,
            plan: .resolve(mode: .quality), filmResource: try await PhotoFilmResources.shared.retain(film))
        let journal = CaptureJournal(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: journal.root) }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let pipeline = CapturePipeline(journal: journal)
        await pipeline.configure(container: container)
        let reserved = await pipeline.reserve(lutBytes: lut.data.count, id: recipe.id)
        XCTAssertEqual(reserved, recipe.id)
        pipeline.enqueue(CaptureResult(imageData: source, livePhotoMovieURL: nil,
            photoDisplayTime: .invalid, requestedLive: false), recipe: recipe, lut: lut)

        let deadline = ContinuousClock.now + .seconds(10)
        while pipeline.lastCompletion == nil && pipeline.lastError == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let photo = try XCTUnwrap(container.mainContext.fetch(FetchDescriptor<Photo>()).first, pipeline.lastError ?? "")
        let assetID = try XCTUnwrap(photo.assetLocalIdentifier)
        deletePhotoFixtureAfterTest(assetID)
        let asset = try XCTUnwrap(AssetImageLoader.shared.asset(id: assetID))
        XCTAssertFalse(PHAssetResource.assetResources(for: asset).contains { $0.type == .adjustmentData })
        let original = await AssetImageLoader.shared.imageData(id: assetID, original: true)
        let saved = try XCTUnwrap(CIImage(data: XCTUnwrap(original)))
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(saved, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 48, y: 36, width: 1, height: 1),
            format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
        XCTAssertLessThan(abs(Int(pixel[0]) - Int(pixel[1])), 10, "The original Photos resource must already be monochrome")
    }

    @MainActor
    func testNumberedCapturesWithTheSameFilenameRetryByAssetIdentifier() async throws {
        try ensurePhotoLibraryAuthorized()
        let data = try Self.syntheticCapture(width: 64, height: 48)
        let date = Date().addingTimeInterval(-120)
        let journal = CaptureJournal(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: journal.root) }
        func save(_ captureID: UUID, journal: CaptureJournal) async throws -> String {
            try await PhotoLibrary.save(imageData: data, creationDate: date, latitude: nil, longitude: nil,
                altitude: nil, locationTimestamp: nil, captureID: captureID, fileNumber: 42, journal: journal)
        }
        let first = UUID(), second = UUID()
        for id in [first, second] {
            try FileManager.default.createDirectory(at: journal.directory(for: id), withIntermediateDirectories: true)
        }
        let a = try await save(first, journal: journal)
        deletePhotoFixtureAfterTest(a)
        let b = try await save(second, journal: journal)
        deletePhotoFixtureAfterTest(b)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(PhotoLibrary.stillFilename(id: a), "OOO_0042.JPG")
        XCTAssertEqual(PhotoLibrary.stillFilename(id: b), "OOO_0042.JPG")
        let reopened = CaptureJournal(root: journal.root)
        let recovered = try await save(first, journal: reopened)
        XCTAssertEqual(try reopened.assetPlaceholder(for: first), a)
        XCTAssertEqual(recovered, a)
        // Only the second photo still has a recovery receipt. The first is an orphan
        // with the same filename and date, and must be backfilled exactly once.
        try reopened.finish(first)
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let reconciler = await PhotoLibraryReconciler.background(container: container)
        await reconciler.reconcileWithLibrary(journal: reopened)
        await reconciler.reconcileWithLibrary(journal: reopened)
        let indexed = try container.mainContext.fetch(FetchDescriptor<Photo>()).compactMap(\.assetLocalIdentifier)
        XCTAssertEqual(indexed.filter { $0 == a || $0 == b }, [a])
    }

    func testFilmAdjustmentUpdatesTheSameAssetAndKeepsTheOriginal() async throws {
        try ensurePhotoLibraryAuthorized()
        let source = try Self.syntheticCapture(width: 768, height: 576)
        let captureID = UUID()
        let date = Date()
        let id = try await PhotoLibrary.save(imageData: source, creationDate: date,
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: captureID)
        deletePhotoFixtureAfterTest(id)
        let initialInfo = try await PhotoLibrary.currentFileInfo(id: id)
        XCTAssertFalse(initialInfo.isEdited)
        XCTAssertNil(initialInfo.originalBytes)
        let image = CIImage(color: CIColor(red: 0.2, green: 0.7, blue: 0.3))
            .cropped(to: CGRect(x: 0, y: 0, width: 768, height: 576))
        let edited = try XCTUnwrap(PhotoImageEncoder.encode(image, context: CIContext(),
            colorSpace: FilmImagePipeline.colorSpace, mode: .quality)?.data)
        let recipe = CaptureRecipe(id: captureID, captureDate: date, filterName: "test-adjustment", displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: FilmPreset.fujiC200.renderProfile,
            grainSeed: 1, location: nil, lutDimension: 2, chromaticSceneCCT: nil, photoDisplayTime: nil)
        try await PhotoLibrary.saveDeferredAdjustment(imageData: edited, id: id, recipe: recipe)
        let fileInfo = try await PhotoLibrary.currentFileInfo(id: id)
        XCTAssertTrue(fileInfo.isEdited)
        let currentFile = try await PhotoLibrary.currentStill(id: id)
        XCTAssertEqual(fileInfo.bytes, Int64(currentFile.data.count))
        if #available(iOS 27, *) {
            let asset = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
            let resource = try XCTUnwrap(PHAssetResource.assetResources(for: asset).first { $0.type == .photo })
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: url) }
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: nil)
            let actualSize = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            XCTAssertEqual(fileInfo.originalBytes, Int64(actualSize))
        }
        let original = await AssetImageLoader.shared.imageData(id: id, original: true)
        let current = await AssetImageLoader.shared.imageData(id: id)
        // PhotoKit may rewrite container metadata. The original's pixel content
        // and dimensions must remain separate from the green film adjustment.
        let originalImage = try XCTUnwrap(CIImage(data: XCTUnwrap(original)))
        let sourceImage = try XCTUnwrap(CIImage(data: source))
        XCTAssertEqual(originalImage.extent.size, CGSize(width: 768, height: 576))
        var originalPixel = [UInt8](repeating: 0, count: 4)
        var sourcePixel = [UInt8](repeating: 0, count: 4)
        let context = CIContext()
        let sample = CGRect(x: 384, y: 288, width: 1, height: 1)
        context.render(originalImage, toBitmap: &originalPixel, rowBytes: 4,
            bounds: sample, format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
        context.render(sourceImage, toBitmap: &sourcePixel, rowBytes: 4,
            bounds: sample, format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
        for channel in 0..<3 {
            XCTAssertLessThanOrEqual(abs(Int(originalPixel[channel]) - Int(sourcePixel[channel])), 2)
        }
        let bytes = try XCTUnwrap(current)
        let decoded = try XCTUnwrap(CIImage(data: bytes))
        XCTAssertEqual(decoded.extent.size, CGSize(width: 768, height: 576))
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(decoded, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
        XCTAssertGreaterThan(pixel[1], pixel[0] + 60, "The current asset must contain the film adjustment")
        XCTAssertEqual(PhotoLibrary.findCapture(id: captureID, creationDate: date), id)
        // Retrying a save updates the existing asset without adding another photo.
        try await PhotoLibrary.saveDeferredAdjustment(imageData: edited, id: id, recipe: recipe)
        XCTAssertEqual(PhotoLibrary.findCapture(id: captureID, creationDate: date), id)
    }

    func testRenderedHEICRoundTripsThroughPhotoLibrary() async throws {
        try ensurePhotoLibraryAuthorized()

        // 1) 构造 5712×4284 的采集原片(带高光/暗部/色块的合成图，触发 halation/bloom/肩部/趾部路径)
        let width = 5712, height = 4284
        let source = try Self.syntheticCapture(width: width, height: height)

        // 2) 普通拍照的自动编码，保留实际 24.47MP 像素和完整胶片处理链。
        let preset = FilmPreset.fujiC200
        let profile = preset.renderProfile
        let lut = try FilmProcessor.shared.loadCubeLUT(resourceName: preset.lutResourceName)
        let renderedResult = FilmProcessor.shared.applyLUTPreservingMetadata(
            imageData: source,
            lutCacheKey: preset.lutResourceName,
            capturedLUT: lut,
            grain: profile.grain,
            grainSeed: 0x1234_5678,
            optics: profile.optics,
            chromatic: profile.effectiveChromatic,
            chromaticSceneCCT: 6_300
        )
        let rendered = try XCTUnwrap(renderedResult, "渲染输出为空——新管线(色温响应/线性光学)产片失败")
        let encodedSource = try XCTUnwrap(CGImageSourceCreateWithData(rendered as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(encodedSource, 0, nil) as? [String: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth as String] as? Int, width)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight as String] as? Int, height)

        // 3) 入库(与 CapturePipeline 同一路径),返回 localIdentifier
        let captureID = UUID()
        let creationDate = Date()
        let savedID = try await PhotoLibrary.save(
            imageData: rendered,
            creationDate: creationDate,
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil,
            captureID: captureID
        )
        deletePhotoFixtureAfterTest(savedID)
        XCTAssertFalse(savedID.isEmpty)

        // 4) 显示链第一环:按 localIdentifier fetch PHAsset(viewer 的取图入口)
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [savedID], options: nil)
        XCTAssertEqual(fetched.count, 1, "fetchAssets(withLocalIdentifiers:) 取不到刚保存的资产——viewer 会全黑")

        // 5) 显示链第二环:PHImageManager 预览请求(PhotoImage.preview 的底层)
        let preview = await AssetImageLoader.shared.preview(id: savedID, maxPixel: 2_868)
        XCTAssertNotNil(preview, "PHImageManager 预览请求失败——主图会显示 Unable to load")

        // 6) 显示链第三环:缩略图请求(胶片条底层)
        let thumb = await AssetImageLoader.shared.thumbnail(id: savedID, maxPixel: 600)
        XCTAssertNotNil(thumb, "缩略图请求失败——胶片条会全黑")

        let asset = try XCTUnwrap(fetched.firstObject)
        let recovered = await AssetImageLoader.shared.localStill(for: asset, maxPixel: 600)
        XCTAssertEqual(recovered?.cgImage?.width, 600)
        XCTAssertEqual(recovered?.cgImage?.height, 450)

        // 7) 成片字节本身可被 ImageIO 解码(排除渲染输出损坏)
        let decodable = UIImage(data: rendered)
        XCTAssertNotNil(decodable, "渲染输出的 HEIC 无法解码")
    }

    func testExposureDetentSurvivesPhotoLibraryEncodingAndReopening() async throws {
        try ensurePhotoLibraryAuthorized()
        let source = try Self.syntheticCapture(width: 768, height: 576)
        let id = try await PhotoLibrary.save(imageData: source, creationDate: Date().addingTimeInterval(-120),
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: UUID())
        deletePhotoFixtureAfterTest(id)

        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let context = CIContext(options: [.workingColorSpace: linear])
        // Sample an unclipped strip of the gradient, averaging out codec quantization.
        func luminance(_ image: CIImage) -> Double {
            let strip = CGRect(x: 64, y: 240, width: 64, height: 96)
            let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: strip)])
            var pixel = [Float](repeating: 0, count: 4)
            context.render(average, toBitmap: &pixel, rowBytes: 16, bounds: average.extent, format: .RGBAf, colorSpace: linear)
            return Double(0.2126 * pixel[0] + 0.7152 * pixel[1] + 0.0722 * pixel[2])
        }
        let session = try await PhotoEditSession.open(id: id, films: [])
        let base = try await session.preview(.init())
        let baseline = luminance(CIImage(cgImage: base.image))
        let recipe = PhotoEditRecipe(exposure: 0.1)
        try await session.save(recipe)
        let currentData = await AssetImageLoader.shared.imageData(id: id)
        let current = try XCTUnwrap(CIImage(data: XCTUnwrap(currentData)))
        XCTAssertEqual(log2(luminance(current) / baseline), 0.1, accuracy: 0.03)

        let reopened = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(reopened.initialRecipe, recipe)
        let preview = try await reopened.preview(reopened.initialRecipe)
        XCTAssertEqual(log2(luminance(CIImage(cgImage: preview.image)) / baseline), 0.1, accuracy: 0.02)

        var disabled = recipe
        disabled.disabledAdjustments.insert(.exposure)
        try await reopened.save(disabled)
        let offData = await AssetImageLoader.shared.imageData(id: id)
        let offImage = try XCTUnwrap(CIImage(data: XCTUnwrap(offData)))
        XCTAssertEqual(log2(luminance(offImage) / baseline), 0, accuracy: 0.03)
        let offSession = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(offSession.initialRecipe, disabled)
    }

    func testGalleryEditReopensFromTheSameBaseAndRestoresTheOriginalFraming() async throws {
        try ensurePhotoLibraryAuthorized()
        let metadata: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 16 Pro"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "Wide Camera", kCGImagePropertyExifISOSpeedRatings: [80],
                kCGImagePropertyExifExposureTime: 0.008, kCGImagePropertyExifFNumber: 1.8,
                kCGImagePropertyExifFocalLenIn35mmFilm: 24, kCGImagePropertyExifExposureBiasValue: -0.3
            ]
        ]
        let source = try Self.syntheticCapture(width: 768, height: 576, metadata: metadata)
        let id = try await PhotoLibrary.save(imageData: source, creationDate: Date().addingTimeInterval(-120),
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: UUID())
        deletePhotoFixtureAfterTest(id)

        let films: [FilmSource] = [.preset(.fujiC200)]
        let first = try await PhotoEditSession.open(id: id, films: films)
        var edit = first.initialRecipe
        edit.filmID = FilmPreset.fujiC200.id
        edit.intensity = 0.6
        edit.hue = 32
        edit.tint = -17
        edit.exposure = 0.7
        edit.crop.flipped = true
        edit.crop.straighten = -4.5
        edit.crop.verticalPerspective = 8
        edit.crop.horizontalPerspective = -12
        edit.curve = .preset(.matte)
        edit.crop.aspect = .square
        edit.crop.zoom = 2
        let preview = try await first.preview(edit)
        XCTAssertEqual(preview.image.width, 288)
        XCTAssertEqual(preview.image.height, 288)
        try await first.save(edit)

        let reopened = try await PhotoEditSession.open(id: id, films: films)
        XCTAssertEqual(reopened.initialRecipe, edit)
        await MainActor.run {
            let editor = PhotoEditorState(assetID: id)
            editor.session = reopened
            editor.recipe = reopened.initialRecipe
            XCTAssertFalse(editor.hasPendingEdits)
            XCTAssertFalse(editor.hasCropEdits)

            editor.recipe = .init()
            XCTAssertTrue(editor.hasPendingEdits)
            XCTAssertTrue(editor.hasCropEdits)
            editor.resetCrop()
            XCTAssertEqual(editor.recipe.crop, reopened.initialRecipe.crop)
            XCTAssertNil(editor.recipe.filmID)
            XCTAssertFalse(editor.hasCropEdits)
            XCTAssertTrue(editor.hasPendingEdits)

            editor.recipe.crop.rotateLeft()
            editor.tool = .adjustments
            editor.dragAdjustment(.exposure, to: 0.2)
            let pending = editor.request
            editor.resetEdits()
            XCTAssertEqual(editor.recipe, reopened.initialRecipe)
            XCTAssertFalse(editor.hasPendingEdits)
            XCTAssertFalse(editor.adjusting)
            XCTAssertNotEqual(editor.request, pending)
            var closed = false
            editor.cancel { closed = true }
            XCTAssertTrue(closed)
        }
        let asShotPreview = try await reopened.preview(.init())
        XCTAssertEqual(asShotPreview.image.width, 768)
        let current = await AssetImageLoader.shared.imageData(id: id)
        XCTAssertEqual(ParsedExifInfo.parse(from: try XCTUnwrap(current)).pixelWidth, 288)
        let file = try await PhotoLibrary.currentFileInfo(id: id)
        let look = try XCTUnwrap(file.adjustment).looks(asShot: PhotoFilmLook(filmID: nil, filmName: nil, curve: nil))
        XCTAssertEqual(look.edit?.preset, .fujiC200)
        XCTAssertEqual(look.edit?.curve, .preset(.matte))
        XCTAssertEqual(look.edit?.intensity, 0.6)
        let info = file.exif
        XCTAssertEqual(info.pixelWidth, 288)
        XCTAssertEqual(info.lensModel, "Wide Camera")
        XCTAssertEqual(info.iso, "ISO 80")
        XCTAssertNotNil(info.exposureBias)
        try await reopened.save(PhotoEditRecipe())
        let reset = await AssetImageLoader.shared.imageData(id: id)
        XCTAssertEqual(ParsedExifInfo.parse(from: try XCTUnwrap(reset)).pixelWidth, 768)
    }

    func testDeferredFilmCanBeReplacedFromCameraOriginalAndAsShotBaseSurvivesReopening() async throws {
        try ensurePhotoLibraryAuthorized()
        let source = try Self.syntheticCapture(width: 768, height: 576)
        let captureID = UUID()
        let date = Date().addingTimeInterval(-120)
        let id = try await PhotoLibrary.save(imageData: source, creationDate: date,
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: captureID)
        deletePhotoFixtureAfterTest(id)
        let asShot = try Self.syntheticCapture(width: 480, height: 320)
        var capture = CaptureRecipe(id: captureID, captureDate: date, filterName: FilmPreset.fujiC200.rawValue, displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: FilmPreset.fujiC200.renderProfile,
            grainSeed: 1, location: nil, lutDimension: 2, chromaticSceneCCT: nil, photoDisplayTime: nil)
        capture.curve = .preset(.crossProcess)
        try await PhotoLibrary.saveDeferredAdjustment(imageData: asShot, id: id, recipe: capture)
        let captured = try await PhotoLibrary.currentFileInfo(id: id)
        let record = try XCTUnwrap(captured.adjustment).looks(asShot: .init(filmID: nil, filmName: nil, curve: nil))
        XCTAssertEqual(record.capture?.preset, .fujiC200)
        XCTAssertEqual(record.capture?.curve, .preset(.crossProcess))
        let films: [FilmSource] = [.preset(.ilfordHP5Plus400)]
        let first = try await PhotoEditSession.open(id: id, films: films)
        XCTAssertTrue(first.hasCameraOriginal)
        let asShotPreview = try await first.preview(.init())
        XCTAssertEqual(asShotPreview.image.width, 480)
        var edit = PhotoEditRecipe()
        edit.useCameraOriginal = true
        edit.filmID = FilmPreset.ilfordHP5Plus400.id
        edit.curve = .preset(.crossProcess)
        let preview = try await first.preview(edit)
        XCTAssertEqual(preview.image.width, 768)
        try await first.save(edit)
        let reopened = try await PhotoEditSession.open(id: id, films: films)
        XCTAssertEqual(reopened.initialRecipe, edit)
        let reset = try await reopened.preview(PhotoEditRecipe())
        XCTAssertEqual(reset.image.width, 480, "Returning to As Shot must retain the captured film rendering")
    }

    private func wideColorFixture() async throws -> String {
        try ensurePhotoLibraryAuthorized()
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 128, height: 96, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: p3, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: p3, components: [1, 0, 0, 1])))
        ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
        let bytes = NSMutableData()
        let dst = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dst, try XCTUnwrap(ctx.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        let id = try await PhotoLibrary.save(imageData: bytes as Data, creationDate: Date(), latitude: nil, longitude: nil,
                                             altitude: nil, locationTimestamp: nil, captureID: UUID())
        deletePhotoFixtureAfterTest(id)
        return id
    }

    private func redChannel(_ image: CIImage) throws -> Float {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let context = CIContext(options: [.workingColorSpace: space])
        var pixel = [Float](repeating: 0, count: 4)
        context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 32, y: 32, width: 1, height: 1),
                       format: .RGBAf, colorSpace: space)
        return pixel[0]
    }

    func testPreviewUsesPhotoKitOrientationWhenTheFileTagDiffers() throws {
        let file = try Self.syntheticCapture(width: 128, height: 96, metadata: [kCGImagePropertyOrientation: 6])
        let src = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
        let raw = try XCTUnwrap(CIImage(data: file, options: [.applyOrientationProperty: false]))
        for orientation: Int32 in [1, 2, 6, 8] {
            let preview = CIImage(cgImage: try XCTUnwrap(ImageLoader.downsample(src, maxPixel: 1440, displayOrientation: orientation)))
            let framed = raw.oriented(forExifOrientation: orientation)
            XCTAssertEqual(preview.extent, framed.extent)
            XCTAssertEqual(try redChannel(preview), try redChannel(framed), accuracy: 0.01)
        }
    }

    func testGeometricEditsKeepWideColorInPreviewAndOutputAndResetRevertsAsset() async throws {
        let id = try await wideColorFixture()
        let original = try await PhotoLibrary.currentStill(id: id)
        let originalImage = try XCTUnwrap(CIImage(data: original.data))
        let red = try redChannel(originalImage)
        XCTAssertGreaterThan(red, 1.14)
        var recipe = PhotoEditRecipe()
        recipe.crop.aspect = .square
        recipe.crop.rotateLeft()
        recipe.crop.flipHorizontally()
        let session = try await PhotoEditSession.open(id: id, films: [])
        let initial = try await session.preview(.init())
        let previewRed = try redChannel(CIImage(cgImage: initial.image))
        XCTAssertEqual(previewRed, red, accuracy: 0.025)
        let preview = try await session.preview(recipe)
        XCTAssertEqual(try redChannel(CIImage(cgImage: preview.image)), red, accuracy: 0.025)
        try await session.save(recipe)
        let saved = try await PhotoLibrary.currentStill(id: id)
        let cropped = try XCTUnwrap(CIImage(data: saved.data))
        XCTAssertEqual(cropped.extent.size, CGSize(width: 96, height: 96))
        XCTAssertEqual(try redChannel(cropped), red, accuracy: 0.025)
        let reopened = try await PhotoEditSession.open(id: id, films: [])
        try await reopened.save(.init())
        let latest = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
        let input = try await DeferredPhotoEditingRequest.input(for: latest) { _ in true }
        XCTAssertNil(input.adjustmentData)
        let reset = try await PhotoLibrary.currentStill(id: id)
        XCTAssertEqual(reset.data, original.data)
        await PhotoEditChanges.shared.didSave(assetID: id)
        let displayed = await AssetImageLoader.shared.preview(id: id, maxPixel: 1440)
        let image = CIImage(cgImage: try XCTUnwrap(displayed?.cgImage))
        XCTAssertEqual(image.extent, originalImage.extent)
        XCTAssertEqual(try redChannel(image), previewRed, accuracy: 0.001)
    }

    func testCustomFilmStaysEditableAfterDeletingItsTable() async throws {
        let id = try await wideColorFixture()
        let uuid = UUID()
        let fileName = CustomLUTFiles.importFilename(for: uuid)
        let film = FilmSource.custom(id: uuid, displayName: "Review", iso: 100, fileName: fileName)
        let url = CustomLUTFiles.directory.appendingPathComponent(fileName)
        let cube = try CubeLUT.parse("LUT_3D_SIZE 2\n1 1 1\n0 1 1\n1 0 1\n0 0 1\n1 1 0\n0 1 0\n1 0 0\n0 0 0")
        try FileManager.default.createDirectory(at: CustomLUTFiles.directory, withIntermediateDirectories: true)
        try FilmProcessor.encodeCompiledLUT(cube).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = try await PhotoEditSession.open(id: id, films: [film])
        var recipe = PhotoEditRecipe(filmID: film.id, curve: .preset(.matte), exposure: 0.3)
        recipe.crop.aspect = .square
        recipe.crop.zoom = 2
        let preview = try await session.preview(recipe)
        try await session.save(recipe)
        try FileManager.default.removeItem(at: url)
        FilmProcessor.shared.removeCachedLUT(cacheKey: film.lutCacheKey)
        let reopened = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(reopened.initialRecipe, recipe)
        let restored = try await reopened.preview(recipe)
        XCTAssertEqual(try redChannel(CIImage(cgImage: restored.image)), try redChannel(CIImage(cgImage: preview.image)), accuracy: 0.001)
        recipe.crop = .init()
        try await reopened.save(recipe)
        let uncropped = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(uncropped.initialRecipe, recipe)
        let data = await AssetImageLoader.shared.imageData(id: id)
        XCTAssertEqual(try XCTUnwrap(CIImage(data: XCTUnwrap(data))).extent.size, CGSize(width: 128, height: 96))
    }

    func testLargestCustomFilmSurvivesPhotoKitStorage() async throws {
        let id = try await wideColorFixture()
        let asset = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
        let input = try await DeferredPhotoEditingRequest.input(for: asset)
        let output = PHContentEditingOutput(contentEditingInput: input)
        try Self.syntheticCapture(width: 128, height: 96).write(to: output.renderedContentURL(for: .jpeg))
        let dimension = CubeLUT.maximumDimension
        var table = Data(count: dimension * dimension * dimension * 16)
        table.withUnsafeMutableBytes { buffer in
            var seed: UInt32 = 42
            let values = buffer.bindMemory(to: Float.self)
            for i in values.indices {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                values[i] = i % 4 == 3 ? 1 : Float(seed) / Float(UInt32.max)
            }
        }
        let filmID = UUID()
        defer {
            if let file = CustomLUTFiles.retainedFile(for: filmID) { try? FileManager.default.removeItem(at: file) }
        }
        let recipe = PhotoEditRecipe(filmID: filmID.uuidString)
        var adjustment = PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false, filmName: "Large")
        try adjustment.preserveFilm(CubeLUT(data: table, dimension: dimension), id: filmID)
        XCTAssertNil(adjustment.filmSnapshot)
        output.adjustmentData = try adjustment.encoded()
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).contentEditingOutput = output }
        let updated = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
        let saved = try await DeferredPhotoEditingRequest.input(for: updated) { _ in true }
        let decoded = try XCTUnwrap(PhotoEditSession.Adjustment.decode(saved.adjustmentData))
        let cube = try XCTUnwrap(decoded.resolveFilm(in: []))
        XCTAssertTrue(cube.data == table)
    }

    func testResetOfLegacyRecipeVerifiesOriginalResource() async throws {
        let id = try await wideColorFixture()
        let original = try await PhotoLibrary.currentStill(id: id)
        let asset = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
        let input = try await DeferredPhotoEditingRequest.input(for: asset)
        let output = PHContentEditingOutput(contentEditingInput: input)
        try Self.syntheticCapture(width: 80, height: 64).write(to: output.renderedContentURL(for: .jpeg))
        let recipe = PhotoEditRecipe(exposure: 0.4)
        output.adjustmentData = try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).contentEditingOutput = output }
        let session = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(session.initialRecipe, recipe)
        try await session.save(.init())
        let updated = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
        let reset = try await DeferredPhotoEditingRequest.input(for: updated) { _ in true }
        XCTAssertNil(reset.adjustmentData)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(reset.fullSizeImageURL)), original.data)
    }

    func testResetPreservesThePreviousEditorsRenderedBase() async throws {
        let id = try await wideColorFixture()
        let asset = try XCTUnwrap(AssetImageLoader.shared.asset(id: id))
        let input = try await DeferredPhotoEditingRequest.input(for: asset)
        let output = PHContentEditingOutput(contentEditingInput: input)
        let external = try Self.syntheticCapture(width: 80, height: 64)
        try external.write(to: output.renderedContentURL(for: .jpeg))
        output.adjustmentData = PHAdjustmentData(formatIdentifier: "org.example.other", formatVersion: "1", data: Data([1]))
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: asset).contentEditingOutput = output }
        let previous = try await PhotoLibrary.currentStill(id: id)
        XCTAssertEqual(previous.data, external)
        let session = try await PhotoEditSession.open(id: id, films: [])
        try await session.save(.init(exposure: 0.4))
        let edited = try await PhotoLibrary.currentStill(id: id)
        XCTAssertNotEqual(edited.data, external)
        _ = await AssetImageLoader.shared.preview(id: id, maxPixel: 80)
        let reopened = try await PhotoEditSession.open(id: id, films: [])
        try await reopened.save(.init())
        let reset = try await PhotoLibrary.currentStill(id: id)
        XCTAssertEqual(reset.orientation, previous.orientation)
        XCTAssertEqual(reset.data, external, "Reset should restore the exact bytes of the previous editor's JPEG")
        await PhotoEditChanges.shared.didSave(assetID: id)
        let displayed = await AssetImageLoader.shared.preview(id: id, maxPixel: 80)
        let preview = CIImage(cgImage: try XCTUnwrap(displayed?.cgImage))
        let expected = try XCTUnwrap(CIImage(data: external))
        XCTAssertEqual(try redChannel(preview), try redChannel(expected), accuracy: 0.012)
        let thumbnail = await AssetImageLoader.shared.thumbnail(id: id, maxPixel: 80)
        XCTAssertEqual(try redChannel(CIImage(cgImage: XCTUnwrap(thumbnail?.cgImage))), try redChannel(expected), accuracy: 0.012)
        @MainActor func export() async -> URL? {
            await PhotoShareExporter.export(Photo(assetLocalIdentifier: id, imageData: nil))
        }
        let exported = await export()
        let url = try XCTUnwrap(exported)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: url), external)
    }

    func testCaptureLookCanBeReplacedAndRestoredFromTheSameOriginal() async throws {
        try ensurePhotoLibraryAuthorized()
        let film = FilmSource.preset(.kodakPortra400)
        let other = FilmSource.preset(.fujiC200)
        let source = try Self.syntheticCapture(width: 640, height: 480)
        var curve = CustomFilmCurve(name: "Saved shadows")
        curve.applyTemplate(.matte)
        var compensation = CameraWhiteBalanceCompensation()
        compensation.setTemperature(3)
        compensation.setTint(-2)
        let lut = try await ColorTemperatureLUT.shared.prepare(source: film, curve: .custom(curve), adjustment: compensation.adjustment)
        let resource = try await PhotoFilmResources.shared.retain(film)
        let capture = CaptureRecipe(id: UUID(), captureDate: Date(), filterName: film.id, displayLabel: nil,
            focalLength: 35, outputQuality: nil, profile: film.captureRenderProfile, grainSeed: 974, location: nil,
            lutDimension: lut.dimension, chromaticSceneCCT: 5100, plan: .resolve(mode: .quality),
            colorAdjustment: compensation.adjustment, frozenChromaticGain: .one,
            curve: .custom(curve), lutIntensity: 0.88, filmResource: resource)
        let shot = try XCTUnwrap(CapturePhotoRenderer.render(source: source, recipe: capture, lut: lut,
            rawLUT: nil, grainSeed: capture.grainSeed))
        let id = try await PhotoLibrary.save(imageData: source, creationDate: capture.captureDate,
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: capture.id,
            renderedCapture: (shot, capture))
        deletePhotoFixtureAfterTest(id)
        let session = try await PhotoEditSession.open(id: id, films: [other])
        let baseline = try XCTUnwrap(session.asShotRecipe)
        XCTAssertEqual(session.initialRecipe, capture.editorBaseline)
        XCTAssertEqual(baseline.exposure, 0)
        XCTAssertEqual(baseline.tint, 10)
        var newLook = baseline
        newLook.selectFilm(other.id, saved: session.initialRecipe, capture: baseline, hasCameraOriginal: session.hasCameraOriginal)
        XCTAssertEqual(newLook.intensity, Double(capture.resolvedLUTIntensity))
        newLook.exposure = 0.3
        let preview = try await session.preview(newLook)
        XCTAssertEqual(preview.sourceSize, CGSize(width: 640, height: 480))
        try await session.save(newLook)
        let edited = try await PhotoLibrary.currentStill(id: id).data
        let reopened = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(reopened.initialRecipe, newLook)
        XCTAssertEqual(reopened.asShotRecipe, baseline)
        try await reopened.save(baseline)
        let reset = try await PhotoLibrary.currentStill(id: id).data
        let restored = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(restored.initialRecipe, baseline)

        let context = CIContext()
        func pixels(_ data: Data) throws -> [UInt8] {
            let image = try XCTUnwrap(FilmImagePipeline.decodePhoto(data))
            XCTAssertEqual(image.extent.size, CGSize(width: 640, height: 480))
            var result = [UInt8](repeating: 0, count: 640 * 480 * 4)
            context.render(image, toBitmap: &result, rowBytes: 640 * 4, bounds: image.extent,
                format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
            return result
        }
        let originalGrade = try pixels(shot)
        let restoredGrade = try pixels(reset)
        let changedGrade = try pixels(edited)
        func meanDifference(_ compared: [UInt8]) -> Double {
            let sum = zip(originalGrade, compared).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            return Double(sum) / Double(originalGrade.count)
        }
        XCTAssertLessThan(meanDifference(restoredGrade), 0.5, "As Shot must reproduce the first full-resolution encoding")
        XCTAssertGreaterThan(meanDifference(changedGrade), 2)
    }

    func testEditedDNGKeepsOriginalAndCropsHDRGainMap() async throws {
        guard #available(iOS 18, *) else { throw XCTSkip("HDR gain maps require iOS 18") }
        #if targetEnvironment(simulator)
        guard #available(iOS 26, *) else { throw XCTSkip("This simulator omits HDR gain maps") }
        #endif
        try ensurePhotoLibraryAuthorized()
        let film = FilmSource.preset(.fujiC200)
        let lut = try FilmProcessor.shared.loadLUT(source: film)
        let resource = try await PhotoFilmResources.shared.retain(film)
        let capture = CaptureRecipe(id: UUID(), captureDate: .now, filterName: film.id, displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: film.captureRenderProfile, grainSeed: 108,
            location: nil, lutDimension: lut.dimension, chromaticSceneCCT: nil,
            raw: RawCaptureRecipe(unifiedLUT: lut), plan: .resolve(mode: .hdr, directHDRAvailable: true), lutIntensity: 0.25, filmResource: resource)
        let dng = LinearDNGFixture.make(orientation: 6, brightNeutralPatch: true)
        let shot = try XCTUnwrap(CapturePhotoRenderer.render(source: dng, recipe: capture, lut: lut,
            rawLUT: nil, grainSeed: capture.grainSeed))
        let capturedFile = try XCTUnwrap(CGImageSourceCreateWithData(shot as CFData, nil))
        XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(capturedFile, 0, kCGImageAuxiliaryDataTypeISOGainMap)
            ?? CGImageSourceCopyAuxiliaryDataInfoAtIndex(capturedFile, 0, kCGImageAuxiliaryDataTypeHDRGainMap))
        let id = try await PhotoLibrary.save(imageData: dng, creationDate: capture.captureDate,
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: capture.id,
            renderedCapture: (shot, capture))
        deletePhotoFixtureAfterTest(id)
        let session = try await PhotoEditSession.open(id: id, films: [film])
        var draft = try XCTUnwrap(session.asShotRecipe)
        draft.curve = .preset(.matte)
        draft.crop.aspect = .square
        try await session.save(draft)
        let current = try await PhotoLibrary.currentStill(id: id).data
        let image = try XCTUnwrap(CGImageSourceCreateWithData(current as CFData, nil))
        let pixels = try XCTUnwrap(CGImageSourceCreateImageAtIndex(image, 0, nil))
        XCTAssertEqual(pixels.width, 192)
        XCTAssertEqual(pixels.height, 192)
        XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeISOGainMap)
            ?? CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeHDRGainMap))
        let reopened = try await PhotoEditSession.open(id: id, films: [])
        XCTAssertEqual(reopened.initialRecipe, draft)
        XCTAssertEqual(reopened.asShotRecipe, capture.editorBaseline)
    }

    // MARK: - 辅助

    /// 测试进程照片库授权。注意**不主动 requestAuthorization**——弹窗在测试宿主里无人应答会挂死。
    /// 需先 `xcrun simctl privacy <udid> grant photos leavestylecode.JustShoot`(在 app 安装后执行)。
    private func ensurePhotoLibraryAuthorized() throws {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited:
            return
        default:
            throw XCTSkip("照片库未授权(模拟器需 simctl privacy grant photos leavestylecode.JustShoot,且须在 app 已安装后执行)")
        }
    }

    /// 生成一张带结构的合成"原片":水平亮度渐变 + 高光点 + 色块,编码为 JPEG。
    private static func syntheticCapture(width: Int, height: Int, metadata: [CFString: Any] = [:]) throws -> Data {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        // 暗部→亮部渐变
        let colors = [
            CGColor(colorSpace: cs, components: [0.02, 0.03, 0.05, 1])!,
            CGColor(colorSpace: cs, components: [0.85, 0.75, 0.6, 1])!,
        ]
        let gradient = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: CGFloat(height)), options: [])
        // 高光点(触发 halation/bloom 能量提取)
        ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
        ctx.fillEllipse(in: CGRect(x: width / 5, y: height * 2 / 3, width: width / 12, height: width / 12))
        // 饱和色块(触发色温响应与 LUT)
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.9, 0.2, 0.2, 1])!)
        ctx.fill(CGRect(x: width / 2, y: height / 4, width: width / 5, height: height / 5))
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.1, 0.4, 0.9, 1])!)
        ctx.fill(CGRect(x: width * 3 / 4, y: height / 2, width: width / 6, height: height / 4))
        let image = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }
}

extension XCTestCase {
    /// Wait for PhotoKit's deletion confirmation before the next hosted UI test starts.
    func deletePhotoFixtureAfterTest(_ identifier: String) {
        guard ProcessInfo.processInfo.environment["JUSTSHOOT_KEEP_PHOTO_FIXTURES"] != "1" else { return }
        addTeardownBlock {
            try await PhotoLibrary.delete(localIdentifiers: [identifier])
        }
    }
}
