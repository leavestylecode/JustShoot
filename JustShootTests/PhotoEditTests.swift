import CoreImage
import Photos
import XCTest
@testable import JustShoot

final class PhotoEditTests: XCTestCase {
    @MainActor func testEveryAdjustmentHasAVisibleSystemSymbol() {
        for kind in PhotoAdjustmentSlider.Kind.allCases {
            XCTAssertNotNil(UIImage(systemName: kind.symbol), kind.symbol)
        }
    }

    @MainActor func testExposureRulerFollowsTheFingerBetweenRecipeChanges() throws {
        final class Contact: UITouch {
            var x: CGFloat = 0
            override func location(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 22) }
        }
        let slider = PhotoAdjustmentSlider.Track(kind: .exposure)
        slider.frame = CGRect(x: 0, y: 0, width: 212, height: 44)
        slider.configure(kind: .exposure, range: -0.5...0.5, value: 0)
        slider.layoutIfNeeded()
        let scale = try XCTUnwrap(slider.layer.sublayers?.compactMap { $0 as? CAGradientLayer }.first)
        var liveValues = [Double?]()
        slider.onDrag = { liveValues.append($0) }
        let center = scale.position.x
        let touch = Contact()
        touch.x = 106
        XCTAssertTrue(slider.beginTracking(touch, with: nil))

        touch.x -= 6
        XCTAssertTrue(slider.continueTracking(touch, with: nil))
        slider.configure(kind: .exposure, range: -0.5...0.5, value: 0)
        slider.layoutIfNeeded()
        XCTAssertEqual(scale.position.x, center - 6, accuracy: 0.01)
        XCTAssertEqual(slider.value, 0)
        XCTAssertEqual(try XCTUnwrap(liveValues.last ?? nil), 0.03, accuracy: 0.000001)

        touch.x -= 8
        XCTAssertTrue(slider.continueTracking(touch, with: nil))
        slider.configure(kind: .exposure, range: -0.5...0.5, value: 0.1)
        slider.layoutIfNeeded()
        XCTAssertEqual(scale.position.x, center - 14, accuracy: 0.01)
        XCTAssertEqual(slider.value, 0.1, accuracy: 0.000001)
        slider.endTracking(touch, with: nil)
        slider.layoutIfNeeded()
        XCTAssertEqual(scale.position.x, center - 20, accuracy: 0.01)
        XCTAssertNil(liveValues.last ?? nil)

        slider.configure(kind: .temperature, range: -500...500, value: 50)
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.value, 75)
        slider.configure(kind: .tint, range: -10...10, value: -2)
        slider.accessibilityDecrement()
        XCTAssertEqual(slider.value, -2.5)
    }

    @MainActor func testFineAdjustmentsKeepVoiceOverOnTheSameDetentsAsDragging() {
        let kind = PhotoAdjustmentSlider.Kind.temperature
        let slider = PhotoAdjustmentSlider.Track(kind: kind)
        slider.configure(kind: kind, range: kind.range(initial: 0), value: 475)
        XCTAssertTrue(slider.accessibilityTraits.contains(.adjustable))
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.value, 500)
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.value, 500)
        slider.accessibilityDecrement()
        XCTAssertEqual(slider.value, 475)
    }

    @MainActor func testSavedHalfTenthExposureIsKeptUntilAdjustedInEitherDirection() {
        let kind = PhotoAdjustmentSlider.Kind.exposure
        let slider = PhotoAdjustmentSlider.Track(kind: kind)
        for saved in [0.15, -0.15] {
            let range = kind.range(initial: saved)
            slider.configure(kind: kind, range: range, value: saved)
            XCTAssertEqual(slider.value, Float(saved), accuracy: 0.000001)
            slider.accessibilityIncrement()
            XCTAssertEqual(slider.value, Float(saved + 0.05), accuracy: 0.00001)
            slider.configure(kind: kind, range: range, value: saved)
            slider.accessibilityDecrement()
            XCTAssertEqual(slider.value, Float(saved - 0.05), accuracy: 0.00001)
        }
    }

    @MainActor func testAdjustmentTracksRoundToTheirDisplayedStepsAndStayInRange() {
        let exposure = PhotoAdjustmentSlider.Kind.exposure
        XCTAssertEqual(exposure.quantize(0.26, in: -0.5...0.5), 0.3)
        XCTAssertEqual(exposure.quantize(-0.07, in: -0.5...0.5), -0.1)
        XCTAssertEqual(exposure.quantize(-4, in: -0.5...0.5), -0.5)
        let temperature = PhotoAdjustmentSlider.Kind.temperature
        XCTAssertEqual(temperature.quantize(-41, in: -500...500), -50)
        XCTAssertEqual(temperature.quantize(800, in: -500...500), 500)
        let tint = PhotoAdjustmentSlider.Kind.tint
        XCTAssertEqual(tint.quantize(2.8, in: -10...10), 3)
        XCTAssertEqual(tint.range(initial: -80), -80 ... -60)
        XCTAssertEqual(tint.range(initial: 0), -10...10)
    }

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

    func testPreviewFilmAndCurveReuseMatchesFreshRenderingWhenSwitchingTools() throws {
        let films: [FilmSource] = [.preset(.ilfordHP5Plus400), .preset(.fujiC200)]
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let input = CIImage(color: CIColor(red: 0.28, green: 0.52, blue: 0.15)).cropped(to: bounds)
        let context = FilmProcessor.shared.renderingContext()
        func pixel(_ image: CIImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &bytes, rowBytes: 4, bounds: bounds, format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
            return bytes
        }
        var previous: PhotoEditRender?
        var filter: FilmImagePipeline.LUTFilter?
        for recipe in [PhotoEditRecipe(filmID: films[0].id, exposure: 0.1),
                       .init(filmID: films[0].id, temperatureOffset: 120),
                       .init(filmID: films[1].id, curve: .preset(.matte), tint: 2),
                       .init(curve: .preset(.matte)), .init()] {
            let preview = try PhotoEditRender(recipe, films: films, reusing: previous)
            if previous?.recipe.filmID != recipe.filmID { filter = preview.lut.flatMap(FilmImagePipeline.LUTFilter.init(lut:)) }
            let fresh = try PhotoEditRender(recipe, films: films).apply(to: input)
            XCTAssertEqual(try pixel(preview.apply(to: input, lutFilter: filter)), pixel(fresh))
            previous = preview
        }
    }

    func testOriginalAdjustmentOpensWithNeutralNewControls() throws {
        let recipe = PhotoEditRecipe()
        let encoded = try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded.data) as? [String: Any])
        var old = try XCTUnwrap(payload["recipe"] as? [String: Any])
        for key in ["exposure", "legacyExposure", "hue", "tint", "temperatureOffset"] { old.removeValue(forKey: key) }
        var crop = try XCTUnwrap(old["crop"] as? [String: Any])
        for key in ["flipped", "straighten", "freeRatio"] { crop.removeValue(forKey: key) }
        old["crop"] = crop
        payload["recipe"] = old
        let legacy = PHAdjustmentData(formatIdentifier: encoded.formatIdentifier, formatVersion: "1",
            data: try JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(PhotoEditSession.Adjustment.decode(legacy, films: [])?.recipe, recipe)
        XCTAssertEqual(encoded.formatVersion, "2")

        let savedColor = PhotoEditRecipe(hue: -93, tint: 47, exposure: 1.6)
        let savedData = try JSONEncoder().encode(savedColor)
        var previous = try XCTUnwrap(JSONSerialization.jsonObject(with: savedData) as? [String: Any])
        previous.removeValue(forKey: "temperatureOffset")
        previous.removeValue(forKey: "legacyExposure")
        let reopened = try JSONDecoder().decode(PhotoEditRecipe.self, from: JSONSerialization.data(withJSONObject: previous))
        XCTAssertEqual(reopened, savedColor)

        let grade = PhotoEditRecipe(hue: -93, temperatureOffset: 350, tint: 47, exposure: 1.6)
        let newEdit = try PhotoEditSession.Adjustment(recipe: grade, hasCameraOriginal: false).encoded()
        XCTAssertEqual(newEdit.formatVersion, "4")
        XCTAssertEqual(PhotoEditSession.Adjustment.decode(newEdit, films: [])?.recipe, grade)
        let temperatureOnly = PhotoEditSession.Adjustment(recipe: .init(temperatureOffset: 350), hasCameraOriginal: false)
        XCTAssertEqual(try temperatureOnly.encoded().formatVersion, "3")
    }

    func testExposureScalesLinearLightAcrossShadowsMidtonesAndHighlights() throws {
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let color = try XCTUnwrap(CIColor(red: 0.018, green: 0.18, blue: 0.70, alpha: 1, colorSpace: linear))
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let input = CIImage(color: color).cropped(to: bounds)
        let contexts = [FilmProcessor.shared.renderingContext(), CIContext(options: [.workingColorSpace: linear])]
        for context in contexts {
            for ev in [-0.5, -0.1, 0, 0.1, 0.5] {
                let image = try PhotoEditRender(.init(exposure: ev), films: []).apply(to: input)
                var pixel = [Float](repeating: 0, count: 4)
                context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: bounds, format: .RGBAf, colorSpace: linear)
                for (channel, original) in zip(pixel, [0.018, 0.18, 0.70]) {
                    XCTAssertEqual(log2(Double(channel) / original), ev, accuracy: 0.008)
                }
            }
        }
    }

    @MainActor func testComparingOneAdjustmentKeepsItsSettingAndOtherEffectsWhenReopened() throws {
        let editor = PhotoEditorState(assetID: "test")
        let grade = PhotoEditRecipe(temperatureOffset: 300, tint: -6, exposure: 0.3)
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let input = CIImage(color: .gray).cropped(to: bounds)
        let context = FilmProcessor.shared.renderingContext()
        func pixel(_ recipe: PhotoEditRecipe) throws -> [UInt8] {
            let output = try PhotoEditRender(recipe, films: []).apply(to: input)
            var bytes = [UInt8](repeating: 0, count: 4)
            context.render(output, toBitmap: &bytes, rowBytes: 4, bounds: bounds, format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
            return bytes
        }
        for kind in PhotoEditAdjustment.allCases {
            editor.recipe = grade
            editor.toggleAdjustment(kind)
            let data = try PhotoEditSession.Adjustment(recipe: editor.recipe, hasCameraOriginal: false).encoded()
            XCTAssertEqual(data.formatVersion, "5")
            let reopened = try XCTUnwrap(PhotoEditSession.Adjustment.decode(data, films: []))
            XCTAssertEqual(reopened.recipe, editor.recipe)
            var expected = grade
            expected[keyPath: kind.recipeKey] = 0
            XCTAssertEqual(try pixel(reopened.recipe), try pixel(expected))
            editor.toggleAdjustment(kind)
            XCTAssertEqual(editor.recipe, grade)
        }
    }

    func testOldExposureKeepsItsRenderedLookAndNewDetentsAreRelativeToIt() throws {
        let saved = PhotoEditRecipe(tint: 0, exposure: 0.3)
        let old = PhotoEditSession.Adjustment(recipe: saved, hasCameraOriginal: false)
        let context = FilmProcessor.shared.renderingContext()
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        let input = CIImage(color: .gray).cropped(to: bounds)
        func red(_ image: CIImage) -> Double {
            var pixel = [Float](repeating: 0, count: 4)
            context.render(image, toBitmap: &pixel, rowBytes: 16, bounds: bounds, format: .RGBAf, colorSpace: linear)
            return Double(pixel[0])
        }
        let historical = red(input.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: saved.exposure]))
        for version in ["2", "3"] {
            let data = PHAdjustmentData(formatIdentifier: PhotoEditSession.identifier, formatVersion: version,
                                        data: try JSONEncoder().encode(old))
            var edit = try XCTUnwrap(PhotoEditSession.Adjustment.decode(data, films: []))
            XCTAssertEqual(edit.recipe.exposure, 0)
            XCTAssertEqual(try red(PhotoEditRender(edit.recipe, films: []).apply(to: input)), historical, accuracy: 0.001)
            edit.recipe.exposure = 0.1
            let reopened = try XCTUnwrap(PhotoEditSession.Adjustment.decode(edit.encoded(), films: []))
            XCTAssertEqual(reopened.recipe, edit.recipe)
            let adjusted = try red(PhotoEditRender(reopened.recipe, films: []).apply(to: input))
            XCTAssertEqual(log2(adjusted / historical), 0.1, accuracy: 0.008)
        }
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
        let warm = try pixel(.init(temperatureOffset: 500))
        let cool = try pixel(.init(temperatureOffset: -500))
        XCTAssertGreaterThan(warm[0], cool[0])
        XCTAssertLessThan(warm[2], cool[2])
        XCTAssertThrowsError(try PhotoEditRender(.init(temperatureOffset: 501), films: []))
        XCTAssertThrowsError(try PhotoEditRender(.init(exposure: 3.1), films: []))
        var edit = PhotoEditRecipe()
        edit.crop.straighten = 30
        edit.crop.flipped = true
        let straightened = try PhotoEditRender(edit, films: []).apply(to: source)
        XCTAssertEqual(straightened.extent, source.extent)
        XCTAssertEqual(try pixel(edit)[3], 255)
    }

}
