import XCTest
import SwiftData
import AVFoundation
import CoreImage
import Photos
@testable import JustShoot

@MainActor
final class CaptureLivePhotoRoundTripTests: XCTestCase {
    func testOriginalPairSurvivesCaptureAndReplacementLook() async throws {
        guard LivePhotoEncoderConfiguration.isSupported, PhotoLibrary.isAuthorized else { throw XCTSkip("Requires Photos and Live Photo") }
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appending(path: "source.mov")
        try await CapturePipelineTests.makeVideo(at: movie)
        let paired = root.appending(path: "paired.mov")
        let time = CMTime(value: 3, timescale: 30)
        let pair = try await LivePhotoProcessor.process(sourceURL: movie, lutCacheKey: "identity",
            capturedLUT: FilmMaterial.identity().cube, grain: .disabled, grainBaseSeed: 1, photoDisplayTime: time, outputURL: paired)
        let captureID = try XCTUnwrap(UUID(uuidString: pair.contentIdentifier))
        let film = FilmSource.preset(.fujiC200)
        let cube = try FilmProcessor.shared.loadLUT(source: film)
        let ref = try await PhotoFilmResources.shared.retain(film)
        let recipe = CaptureRecipe(id: captureID, captureDate: Date(), filterName: film.id, displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: film.captureRenderProfile, grainSeed: 187, location: nil,
            lutDimension: cube.dimension, chromaticSceneCCT: nil, photoDisplayTime: time.seconds,
            plan: .resolve(mode: .livePhoto), curve: .preset(.none), lutIntensity: 0.88, filmResource: ref)
        let still = CIImage(color: CIColor(red: 0.7, green: 0.3, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 240))
            .settingProperties([kCGImagePropertyMakerAppleDictionary as String: ["17": pair.contentIdentifier]])
        let bytes = try XCTUnwrap(PhotoImageEncoder.encode(still, context: CIContext(), colorSpace: FilmImagePipeline.colorSpace)?.data)
        let id = try await PhotoLibrary.save(imageData: bytes, creationDate: recipe.captureDate,
            latitude: nil, longitude: nil, altitude: nil, locationTimestamp: nil, captureID: captureID, pairedVideo: paired)
        deletePhotoFixtureAfterTest(id)
        let shot = try XCTUnwrap(CapturePhotoRenderer.render(source: bytes, recipe: recipe, lut: cube, rawLUT: nil,
            contentIdentifier: captureID.uuidString, grainSeed: FilmGrainRenderer.temporalSeed(base: recipe.grainSeed, seconds: time.seconds)))
        try await PhotoLibrary.applyInitialLiveLook(id: id, capture: recipe, lut: cube, renderedStill: shot)
        let session = try await PhotoEditSession.open(id: id, films: [film])
        XCTAssertEqual(session.initialRecipe, recipe.editorBaseline)
        var change = session.initialRecipe
        change.curve = .preset(.matte)
        change.crop.aspect = .square
        try await session.save(change)
        let reopened = try await PhotoEditSession.open(id: id, films: [film])
        XCTAssertEqual(reopened.initialRecipe, change)
        XCTAssertEqual(reopened.asShotRecipe, recipe.editorBaseline)
        let editedStill = try await PhotoLibrary.currentStill(id: id).data
        let file = try XCTUnwrap(CGImageSourceCreateWithData(editedStill as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [String: Any])
        XCTAssertEqual(properties[kCGImagePropertyDepth as String] as? Int, 10)
        let live = await AssetImageLoader.shared.livePhoto(id: id, targetSize: CGSize(width: 200, height: 200))
        let size = try XCTUnwrap(live).size
        XCTAssertEqual(size.width, size.height, accuracy: 1)
        try await reopened.save(recipe.editorBaseline)
    }

    func testProcessedLivePhotoSavesOnePairedAssetAndLoadsForPlayback() async throws {
        guard LivePhotoEncoderConfiguration.isSupported else { throw XCTSkip("Live Photo capture requires iOS 18") }
        guard PhotoLibrary.isAuthorized else { throw XCTSkip("Photos access is required for the round trip") }
        let journal = CaptureJournal(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: journal.root) }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let pipeline = CapturePipeline(journal: journal)
        await pipeline.configure(container: container)
        let lut = try CubeLUT.parse("LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1")
        let film = FilmSource.preset(.fujiC200)
        let resource = try await PhotoFilmResources.shared.retain(film)
        let captureID = UUID()
        let date = Date()
        let displayTime = CMTime(value: 3, timescale: 30)
        let recipe = CaptureRecipe(id: captureID, captureDate: date, filterName: "live-round-trip", displayLabel: nil,
            focalLength: 24, outputQuality: nil, profile: FilmSource.preset(.fujiC200).captureRenderProfile,
            grainSeed: 1, location: nil, lutDimension: lut.dimension, chromaticSceneCCT: nil,
            photoDisplayTime: displayTime.seconds, plan: .resolve(mode: .livePhoto), filmResource: resource)
        let sourceMovie = FileManager.default.temporaryDirectory.appendingPathComponent("\(captureID).mov")
        defer { try? FileManager.default.removeItem(at: sourceMovie) }
        try await CapturePipelineTests.makeVideo(at: sourceMovie)
        let image = CIImage(color: CIColor(red: 0.7, green: 0.3, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
        let bytes = try XCTUnwrap(CIContext().jpegRepresentation(of: image, colorSpace: FilmImagePipeline.colorSpace))
        let reserved = await pipeline.reserve(lutBytes: lut.data.count, id: captureID)
        XCTAssertEqual(reserved, captureID)
        await pipeline.checkpointStill(CaptureStill(imageData: bytes, pendingLivePhotoMovieURL: sourceMovie), recipe: recipe, lut: lut)
        pipeline.enqueue(CaptureResult(imageData: bytes, livePhotoMovieURL: sourceMovie,
            photoDisplayTime: displayTime, requestedLive: true), recipe: recipe, lut: lut)
        let deadline = Date().addingTimeInterval(30)
        while pipeline.lastCompletion?.captureID != captureID && Date() < deadline {
            if pipeline.lastError != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(pipeline.lastCompletion?.captureID, captureID, pipeline.lastError ?? "Live Photo did not finish saving")
        let rows = try container.mainContext.fetch(FetchDescriptor<Photo>())
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.isLivePhoto)
        let assetID = try XCTUnwrap(row.assetLocalIdentifier)
        deletePhotoFixtureAfterTest(assetID)
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject)
        XCTAssertTrue(asset.mediaSubtypes.contains(.photoLive))
        let resources = PHAssetResource.assetResources(for: asset)
        XCTAssertEqual(resources.filter { $0.type == .photo }.count, 1)
        XCTAssertEqual(resources.filter { $0.type == .pairedVideo }.count, 1)
        XCTAssertFalse(resources.contains { [.adjustmentData, .fullSizePhoto, .fullSizePairedVideo].contains($0.type) },
            "The first Photos resources must already contain the film on both parts of the pair")
        let live = await AssetImageLoader.shared.livePhoto(id: assetID, targetSize: CGSize(width: 320, height: 240))
        XCTAssertNotNil(live, "The saved pair must load through the detail view's playback path")
        XCTAssertEqual(PhotoLibrary.stillFilename(id: assetID), "OOO_0001.HEIC")
        let movie = try XCTUnwrap(resources.first { $0.type == .pairedVideo })
        if #available(iOS 27, *) { XCTAssertEqual(movie.filename, "OOO_0001.MOV") }
        else { XCTAssertEqual(movie.originalFilename, "OOO_0001.MOV") }
        let shared = await PhotoShareExporter.export(row)
        let url = try XCTUnwrap(shared)
        defer { ShareExportDirectory.application.remove(files: [url]) }
        XCTAssertEqual(url.lastPathComponent, "OOO_0001.JPG")
        let session = try await PhotoEditSession.open(id: assetID, films: [])
        var edit = PhotoEditRecipe()
        edit.curve = .preset(.matte)
        edit.crop.aspect = .square
        try await session.save(edit)
        let updated = try XCTUnwrap(AssetImageLoader.shared.asset(id: assetID))
        XCTAssertTrue(updated.mediaSubtypes.contains(.photoLive))
        let edited = await AssetImageLoader.shared.livePhoto(id: assetID, targetSize: CGSize(width: 240, height: 240))
        let size = try XCTUnwrap(edited).size
        XCTAssertEqual(size.width, size.height, accuracy: 1)
        let reopened = try await PhotoEditSession.open(id: assetID, films: [])
        try await reopened.save(.init())
        let reset = try XCTUnwrap(AssetImageLoader.shared.asset(id: assetID))
        let input = try await DeferredPhotoEditingRequest.input(for: reset) { _ in true }
        XCTAssertNil(input.adjustmentData)
        let restored = await AssetImageLoader.shared.livePhoto(id: assetID, targetSize: CGSize(width: 320, height: 240))
        XCTAssertEqual(try XCTUnwrap(restored).size, try XCTUnwrap(live).size)
        XCTAssertTrue(try journal.jobs().isEmpty)
        await pipeline.retryPending()
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<Photo>()), 1)
    }
}
