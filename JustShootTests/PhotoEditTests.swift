import CoreImage
import Photos
import XCTest
@testable import JustShoot

final class PhotoEditTests: XCTestCase {
    func testCropUsesTopLeftAnchorsAndIntegerPixelsAtEveryRotation() throws {
        let extent = CGRect(x: -10, y: 20, width: 301, height: 200)
        var recipe = PhotoEditRecipe()
        XCTAssertEqual(recipe.crop.rect(in: extent), extent)
        recipe.crop.aspect = .square
        recipe.crop.zoom = 2
        recipe.crop.x = 1
        recipe.crop.y = 0
        XCTAssertEqual(recipe.crop.rect(in: extent), CGRect(x: 191, y: 120, width: 100, height: 100))
        recipe.crop.aspect = .original
        recipe.crop.zoom = 1
        recipe.crop.turns = 1
        let input = CIImage(color: .red).cropped(to: extent)
        let output = try PhotoEditRender(recipe, films: []).apply(to: input)
        XCTAssertEqual(output.extent, CGRect(x: 0, y: 0, width: 200, height: 301))
    }

    func testOnlyReproducibleRecipesCanRequestTheAdjustmentBase() throws {
        var recipe = PhotoEditRecipe()
        recipe.filmID = FilmPreset.fujiC200.id
        recipe.curve = .custom(CustomFilmCurve(name: "Personal"))
        let films: [FilmSource] = [.preset(.fujiC200)]
        func adjustment(_ recipe: PhotoEditRecipe) throws -> PHAdjustmentData {
            try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
        }
        XCTAssertEqual(PhotoEditSession.Adjustment.decode(try adjustment(recipe), films: films)?.recipe, recipe)
        XCTAssertNil(PhotoEditSession.Adjustment.decode(try adjustment(recipe), films: []))
        recipe.crop.turns = -1
        XCTAssertNil(PhotoEditSession.Adjustment.decode(try adjustment(recipe), films: films))
        XCTAssertThrowsError(try PhotoEditRender(recipe, films: films))
    }

    func testZeroFilmIntensityKeepsInputAndTheToneCurveStillApplies() throws {
        let source = CIImage(color: CIColor(red: 0.9, green: 0.1, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 24))
        let films = [FilmSource.preset(.ilfordHP5Plus400)]
        let context = FilmProcessor.shared.renderingContext()
        func sample(_ edit: PhotoEditRecipe) throws -> [UInt8] {
            let output = try PhotoEditRender(edit, films: films).apply(to: source)
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 1, y: 1, width: 1, height: 1),
                           format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
            return pixel
        }
        let original = try sample(.init())
        var edit = PhotoEditRecipe(filmID: films[0].id)
        XCTAssertNotEqual(try sample(edit), original)
        edit.intensity = 0
        XCTAssertEqual(try sample(edit), original)
        edit.curve = .preset(.matte)
        XCTAssertNotEqual(try sample(edit), original)
    }

    func testOriginalAdjustmentOpensWithNeutralNewControls() throws {
        let recipe = PhotoEditRecipe()
        let encoded = try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded.data) as? [String: Any])
        var old = try XCTUnwrap(payload["recipe"] as? [String: Any])
        for key in ["exposure", "hue", "tint"] { old.removeValue(forKey: key) }
        var crop = try XCTUnwrap(old["crop"] as? [String: Any])
        for key in ["flipped", "straighten", "freeRatio"] { crop.removeValue(forKey: key) }
        old["crop"] = crop
        payload["recipe"] = old
        let legacy = PHAdjustmentData(formatIdentifier: encoded.formatIdentifier, formatVersion: "1",
            data: try JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(PhotoEditSession.Adjustment.decode(legacy, films: [])?.recipe, recipe)
        XCTAssertEqual(encoded.formatVersion, "2")
    }

    func testLockedAndFreeCornerDragsPreserveTheOppositeCorner() {
        let size = CGSize(width: 800, height: 600)
        var initial = PhotoEditCrop()
        let delta = CGSize(width: 180, height: 40)
        let locked = initial.resizing(.topLeft, translation: delta, in: size)
        let frame = locked.selection(in: size)
        XCTAssertEqual(frame.maxX, 800, accuracy: 0.001)
        XCTAssertEqual(frame.maxY, 600, accuracy: 0.001)
        XCTAssertEqual(frame.width / frame.height, 4.0 / 3, accuracy: 0.001)
        initial.changeAspect(to: .freeform, in: size)
        var free = initial.resizing(.topLeft, translation: delta, in: size)
        XCTAssertEqual(free.rect(in: CGRect(origin: .zero, size: size)), CGRect(x: 180, y: 0, width: 620, height: 560))
        free.changeAspect(to: .locked, in: size)
        XCTAssertEqual(free.rect(in: CGRect(origin: .zero, size: size)), CGRect(x: 180, y: 0, width: 620, height: 560))
        free.rotateLeft()
        let rotated = free.selection(in: CGSize(width: 600, height: 800))
        XCTAssertEqual(rotated.minX, 40, accuracy: 0.001)
        XCTAssertEqual(rotated.maxY, 620, accuracy: 0.001)
        free.flipHorizontally()
        XCTAssertEqual(free.selection(in: CGSize(width: 600, height: 800)).minX, 0, accuracy: 0.001)
    }

    func testColorControlsAffectPixelsAndRejectInvalidAdjustments() throws {
        let context = FilmProcessor.shared.renderingContext()
        let source = CIImage(color: CIColor(red: 0.45, green: 0.3, blue: 0.2))
            .cropped(to: CGRect(x: 0, y: 0, width: 200, height: 160))
        func pixel(_ recipe: PhotoEditRecipe) throws -> [UInt8] {
            let image = try PhotoEditRender(recipe, films: []).apply(to: source)
            var rgba = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &rgba, rowBytes: 4, bounds: CGRect(x: 50, y: 50, width: 1, height: 1),
                           format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
            return rgba
        }
        let neutral = try pixel(.init())
        for adjustment in [PhotoEditRecipe(hue: 90), .init(tint: 70), .init(exposure: 1)] {
            XCTAssertNotEqual(try pixel(adjustment), neutral)
        }
        XCTAssertThrowsError(try PhotoEditRender(.init(exposure: 3.1), films: []))
        var edit = PhotoEditRecipe()
        edit.crop.straighten = 30
        edit.crop.flipped = true
        let straightened = try PhotoEditRender(edit, films: []).apply(to: source)
        XCTAssertEqual(straightened.extent, source.extent)
        XCTAssertEqual(try pixel(edit)[3], 255)
    }

    func testPhotosAlbumLinkUsesTheCollectionAndAssetUUIDs() throws {
        let album = UUID()
        let asset = UUID()
        let url = try XCTUnwrap(PhotoLibrary.albumURL(albumID: "\(album)/L0/040", assetID: "\(asset)/L0/001"))
        XCTAssertEqual(url.host, "album")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [
            URLQueryItem(name: "uuid", value: album.uuidString),
            URLQueryItem(name: "revealassetuuid", value: asset.uuidString)
        ])
        XCTAssertNil(PhotoLibrary.albumURL(albumID: "unknown", assetID: asset.uuidString))
        XCTAssertNil(PhotoLibrary.albumURL(albumID: album.uuidString, assetID: ""))
    }

    func testPhotosSearchEncodesTheFilenameAsOneQueryValue() throws {
        let url = try XCTUnwrap(PhotoLibrary.searchURL(filename: "A & B#1.HEIC"))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "searchTerm", value: "A & B#1")])
        XCTAssertNil(PhotoLibrary.searchURL(filename: ""))
    }
}
