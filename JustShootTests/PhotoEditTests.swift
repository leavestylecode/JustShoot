import CoreImage
import Photos
import XCTest
@testable import JustShoot

final class PhotoEditTests: XCTestCase {
    @MainActor func testPhotoFilmOptionAppearsOnlyWhenTheSavedFilmIsMissing() throws {
        let film = FilmSource.preset(.kodakPortra400)
        let saved = PhotoEditRecipe(filmID: film.id)
        typealias PhotoFilm = PhotoEditFilmStrip.PhotoFilm
        XCTAssertNil(PhotoFilm(saved: saved, name: nil, catalog: [film], visible: [film]))
        XCTAssertNil(PhotoFilm(saved: .init(), name: nil, catalog: [film], visible: []))
        let hidden = try XCTUnwrap(PhotoFilm(saved: saved, name: nil, catalog: [film], visible: []))
        XCTAssertEqual(hidden.source, film)
        XCTAssertEqual(hidden.name, film.displayName)
        let missingPreset = try XCTUnwrap(PhotoFilm(saved: saved, name: nil, catalog: [], visible: []))
        XCTAssertEqual(missingPreset.source, film)
        XCTAssertEqual(missingPreset.name, film.displayName)

        let removed = PhotoEditRecipe(filmID: UUID().uuidString)
        let option = try XCTUnwrap(PhotoFilm(saved: removed, name: "Review", catalog: [film], visible: [film]))
        XCTAssertEqual(option.id, removed.filmID)
        XCTAssertEqual(option.name, "Review")
        XCTAssertNil(option.source)
    }

    @MainActor func testRetiredFilmRemainsAvailableForThePhotoThatUsedIt() throws {
        let visible = FilmPagePreferences.catalogPresets.map(FilmSource.preset)
        let retired: [FilmPreset] = [.fujiRawASTIA, .fujiSuperiaXTRA400, .kodakPortra800,
                                     .kodakTMax100, .fujiRawVelvia, .fujiVelvia50]
        let processor = FilmProcessor()
        for preset in retired {
            let source = FilmSource.preset(preset)
            XCTAssertFalse(visible.contains(source))
            let saved = PhotoEditRecipe(filmID: preset.id)
            let option = try XCTUnwrap(PhotoEditFilmStrip.PhotoFilm(saved: saved, name: nil, catalog: visible, visible: visible))
            XCTAssertEqual(option.source, source)
            XCTAssertFalse(try processor.loadLUT(source: source).data.isEmpty)
        }
    }

    @MainActor func testFilmPickerOnlyOffersBaseCardsForTwoDistinctSourceImages() {
        typealias Base = PhotoEditFilmStrip.BaseOption
        XCTAssertTrue(Base.available(hasCameraOriginal: false, hasCaptureRecipe: false).isEmpty)
        XCTAssertTrue(Base.available(hasCameraOriginal: true, hasCaptureRecipe: true).isEmpty)
        XCTAssertEqual(Base.available(hasCameraOriginal: true, hasCaptureRecipe: false), [.asShot, .cameraOriginal])
    }

    @MainActor func testSelectingAFilmBasePreservesTheRestOfTheEdit() {
        typealias Base = PhotoEditFilmStrip.BaseOption
        var starting = PhotoEditRecipe(filmID: FilmPreset.fujiC200.id, intensity: 0.45,
                                       curve: .custom(.init(name: "Shadows")), temperatureOffset: 200,
                                       tint: 0.1, exposure: 0.5)
        starting.crop.aspect = .square
        let cases: [(Base, Bool)] = [(.asShot, false), (.cameraOriginal, true)]
        for (option, original) in cases {
            var recipe = starting
            var expected = starting
            expected.filmID = nil
            expected.useCameraOriginal = original
            XCTAssertFalse(option.isSelected(in: recipe))
            option.apply(to: &recipe)
            XCTAssertEqual(recipe, expected)
            XCTAssertTrue(option.isSelected(in: recipe))
            XCTAssertNotNil(UIImage(systemName: option.symbol))
        }
    }

    func testSwitchingFilmsUsesTheCaptureOrEditorDefaultAndReselectingUsesTheSavedSettings() {
        let capture = PhotoEditRecipe(useCameraOriginal: true, filmID: FilmPreset.kodakPortra400.id, intensity: 0.88)
        let savedID = UUID().uuidString
        let saved = PhotoEditRecipe(filmID: savedID, intensity: 0.64)
        let replacement = FilmPreset.fujiC200.id
        for source in [capture, nil] {
            var draft = saved
            draft.exposure = 0.4
            draft.curve = .preset(.matte)
            draft.crop.aspect = .square
            var expected = draft
            expected.filmID = replacement
            expected.intensity = source == nil ? 1 : 0.88
            expected.useCameraOriginal = true
            draft.selectFilm(replacement, saved: saved, capture: source, hasCameraOriginal: true)
            XCTAssertEqual(draft, expected)
            draft.selectFilm(savedID, saved: saved, capture: source, hasCameraOriginal: true)
            XCTAssertEqual(draft.filmID, savedID)
            XCTAssertEqual(draft.intensity, saved.intensity)
            XCTAssertEqual(draft.useCameraOriginal, saved.useCameraOriginal)
            XCTAssertEqual(draft.curve, expected.curve)
            XCTAssertEqual(draft.exposure, expected.exposure)
            XCTAssertEqual(draft.crop, expected.crop)
        }
    }

    @MainActor func testCurveStripKeepsThePhotosVersionWhileTryingLibraryCurves() {
        typealias Options = PhotoEditCurveStrip.Options
        let definition = CustomFilmCurve(name: "Shadows")
        let photo = PhotoEditCurve.custom(definition)
        var newer = definition
        newer.applyTemplate(.matte)
        let entry = FilmCurveLibrary.Entry.custom(newer)
        let opened = Options(photo: photo, selected: photo, entries: [entry])
        XCTAssertEqual(opened.photoID, Options.photo)
        XCTAssertEqual(opened.selectedID, Options.photo)
        let changed = Options(photo: photo, selected: entry.editCurve, entries: [entry])
        XCTAssertEqual(changed.photoID, Options.photo)
        XCTAssertEqual(changed.selectedID, entry.id)
        let hiddenDuringEdit = Options(photo: photo, selected: entry.editCurve, entries: [])
        XCTAssertEqual(hiddenDuringEdit.selectedID, Options.draft)

        var renamed = definition
        renamed.name = "Soft shadows"
        let sameVersion = FilmCurveLibrary.Entry.custom(renamed)
        let visible = Options(photo: photo, selected: photo, entries: [sameVersion])
        XCTAssertEqual(visible.photoID, sameVersion.id)
        XCTAssertEqual(visible.selectedID, sameVersion.id)
    }

    func testRecordedCurveUsesItsControlPointsWhenTheLibraryChanges() {
        let original = CustomFilmCurve(name: "Shadows")
        let recorded = PhotoEditCurve.custom(original)
        var current = original
        current.name = "Dark tones"
        current.isVisible.toggle()
        current.updatedAt = original.updatedAt.addingTimeInterval(60)
        XCTAssertTrue(recorded.hasSameVersion(as: .custom(current)))
        let shot = PhotoEditRecipe(curve: recorded)
        let renamed = PhotoEditRecipe(curve: .custom(current))
        XCTAssertTrue(renamed.matchesEdits(in: shot))
        current.applyTemplate(.matte)
        XCTAssertFalse(recorded.hasSameVersion(as: .custom(current)))
        XCTAssertFalse(recorded.hasSameVersion(as: .custom(CustomFilmCurve(name: original.name))))
    }

    func testPendingEditsAreRelativeToTheSettingsAtEntry() {
        let shot = PhotoEditRecipe(useCameraOriginal: true, filmID: FilmPreset.fujiC200.id, intensity: 0.88)
        var saved = shot
        saved.intensity = 0.4
        saved.crop.aspect = .square
        XCTAssertTrue(saved.matchesEdits(in: saved))
        XCTAssertFalse(shot.matchesEdits(in: saved))
        var draft = saved
        draft.tint = 10
        XCTAssertFalse(draft.matchesEdits(in: saved))
        draft.tint = saved.tint
        XCTAssertTrue(draft.matchesEdits(in: saved))
    }

    @MainActor func testEveryAdjustmentHasAVisibleSystemSymbol() {
        for kind in PhotoEditAdjustment.allCases {
            XCTAssertNotNil(UIImage(systemName: kind.symbol), kind.symbol)
        }
    }

    @MainActor func testNativeRulerPreviewsBetweenLevelsAndCommitsDecelerationEndpoint() throws {
        let track = PhotoAdjustmentSlider.Track(kind: .adjustment(.exposure))
        track.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        track.layoutIfNeeded()
        let scroll = try XCTUnwrap(track.subviews.compactMap { $0 as? UIScrollView }.first)
        let center = scroll.contentOffset.x
        let unit = center / 100
        let pixel = 1 / track.traitCollection.displayScale
        var live: Double?
        var detent: Double?
        track.onDrag = { live = $0 }
        track.onDetent = { detent = $0 }
        track.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.x = center + 12.4 * unit
        XCTAssertEqual(try XCTUnwrap(live), 12.4, accuracy: pixel / unit)
        XCTAssertEqual(detent, 12)
        track.configure(kind: .adjustment(.exposure), position: 12)
        XCTAssertEqual(scroll.contentOffset.x, center + 12.4 * unit, accuracy: pixel)
        track.scrollViewDidEndDragging(scroll, willDecelerate: true)
        scroll.contentOffset.x = center + 33.7 * unit
        track.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(detent, 34)
        XCTAssertNil(live)
        XCTAssertEqual(scroll.contentOffset.x, center + 34 * unit, accuracy: pixel)

        track.scrollViewWillBeginDragging(scroll)
        track.configure(kind: .adjustment(.tint), position: -25)
        track.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(track.value, -25)
        XCTAssertEqual(detent, 34, "An interrupted exposure scroll cannot edit the new dial")
    }

    @MainActor func testCropRulerKeepsTenthsThroughDecelerationAndAxisSwitches() throws {
        let track = PhotoAdjustmentSlider.Track(kind: .crop(.straighten))
        track.frame = CGRect(x: 0, y: 0, width: 320, height: 44)
        track.layoutIfNeeded()
        let scroll = try XCTUnwrap(track.subviews.compactMap { $0 as? UIScrollView }.first)
        var committed: Double?
        track.onDetent = { committed = $0 }
        for axis in PhotoCropAxis.allCases {
            let kind = PhotoAdjustmentSlider.Kind.crop(axis)
            XCTAssertEqual(kind.reading(at: -0.02), 0.formatted())
            XCTAssertEqual(kind.reading(at: 0.3), 0.3.formatted())
            track.configure(kind: kind, position: 0)
            track.layoutIfNeeded()
            XCTAssertEqual(track.maximumValue, Float(axis.limit))
            XCTAssertEqual(track.minimumValue, Float(-axis.limit))
            let center = scroll.contentOffset.x
            XCTAssertEqual(center, axis.limit * 9, accuracy: 0.01)
            track.scrollViewWillBeginDragging(scroll)
            scroll.contentOffset.x = center + 3
            XCTAssertEqual(try XCTUnwrap(committed), 0.3, accuracy: 0.001)
            track.configure(kind: kind, position: 0.3)
            track.scrollViewDidEndDragging(scroll, willDecelerate: true)
            scroll.contentOffset.x = center - 12
            track.scrollViewDidEndDecelerating(scroll)
            XCTAssertEqual(try XCTUnwrap(committed), -1.3, accuracy: 0.001)
            track.accessibilityIncrement()
            XCTAssertEqual(track.value, -0.3, accuracy: 0.001)
            track.configure(kind: kind, position: axis.limit - 0.2)
            track.accessibilityIncrement()
            XCTAssertEqual(track.value, Float(axis.limit))
        }
        track.scrollViewWillBeginDragging(scroll)
        track.configure(kind: .crop(.straighten), position: 4.7)
        committed = nil
        track.scrollViewDidEndDecelerating(scroll)
        XCTAssertNil(committed)
        XCTAssertEqual(track.value, 4.7, accuracy: 0.001)
    }

    @MainActor func testVoiceOverMovesOneDisplayedIntegerAndClampsAtBothEnds() {
        let slider = PhotoAdjustmentSlider.Track(kind: .adjustment(.temperature))
        XCTAssertTrue(slider.accessibilityTraits.contains(.adjustable))
        slider.configure(kind: .adjustment(.temperature), position: -99.4)
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.value, -99)
        slider.accessibilityDecrement()
        slider.accessibilityDecrement()
        XCTAssertEqual(slider.value, -100)
        slider.configure(kind: .adjustment(.exposure), position: 99.4)
        slider.accessibilityIncrement()
        slider.accessibilityIncrement()
        XCTAssertEqual(slider.value, 100)
    }

    @MainActor func testAllRulersReleaseCrossedMarksAndReverseTheHighlight() throws {
        let ruler = PhotoAdjustmentSlider.Ruler()
        let bounds = CGRect(x: 0, y: 0, width: 690, height: 44)
        let kinds = PhotoEditAdjustment.allCases.map(PhotoAdjustmentSlider.Kind.adjustment)
            + PhotoCropAxis.allCases.map(PhotoAdjustmentSlider.Kind.crop)
        for kind in kinds {
            ruler.layout(for: kind, in: bounds, startX: 160, baseline: 34, spacing: 9.25, reversed: false, traits: .current)
            ruler.select(at: 0, engaged: false, animatePassage: false)
            let strokes = try XCTUnwrap(ruler.layer.sublayers?.first?.mask?.sublayers)
            let highlight = try XCTUnwrap(ruler.layer.sublayers?.last)
            let zero = strokes.count / 2
            XCTAssertTrue(ruler.isAtZeroMark)
            XCTAssertLessThan(ruler.layer.opacity, 1)
            XCTAssertTrue(strokes.allSatisfy { $0.animation(forKey: "passage") == nil })

            XCTAssertEqual(strokes.count, 2 * Int(kind.limit) / kind.unitsPerMark + 1)
            let step = Double(kind.unitsPerMark)
            ruler.select(at: 2.4 * step, engaged: true, animatePassage: true)
            XCTAssertEqual(ruler.layer.opacity, 1)
            XCTAssertEqual(highlight.position, strokes[zero + 2].position)
            XCTAssertEqual(highlight.frame.height, strokes[zero].bounds.height * 2)
            XCTAssertNil(strokes[zero + 3].animation(forKey: "passage"))
            for stroke in strokes[zero...zero + 1] {
                let passage = try XCTUnwrap(stroke.animation(forKey: "passage") as? CAAnimationGroup)
                XCTAssertEqual(passage.duration, 0.23, accuracy: 0.001)
            }
            ruler.select(at: 1.4 * step, engaged: true, animatePassage: true)
            XCTAssertNil(strokes[zero + 1].animation(forKey: "passage"))
            XCTAssertNotNil(strokes[zero + 2].animation(forKey: "passage"))
            XCTAssertEqual(highlight.position, strokes[zero + 1].position)
        }
    }

    @MainActor func testRulerReflectsItsPaletteInRTLAndCanMoveWithoutATrail() throws {
        let ruler = PhotoAdjustmentSlider.Ruler()
        let palettes: [(PhotoEditAdjustment, UIColor, UIColor)] = [
            (.exposure, .label, .label), (.temperature, .systemBlue, .systemOrange), (.tint, .systemGreen, .systemPurple)
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            for (kind, low, high) in palettes {
                ruler.layout(for: .adjustment(kind), in: CGRect(x: 0, y: 0, width: 690, height: 44), startX: 160, baseline: 34,
                             spacing: 9.25, reversed: true, traits: traits)
                let ink = try XCTUnwrap(ruler.layer.sublayers?.first as? CAGradientLayer)
                let strokes = try XCTUnwrap(ink.mask?.sublayers)
                let colors = try XCTUnwrap(ink.colors as? [CGColor])
                let minimum = try XCTUnwrap(strokes.first)
                let maximum = try XCTUnwrap(strokes.last)
                let highlight = try XCTUnwrap(ruler.layer.sublayers?.last)
                XCTAssertGreaterThan(minimum.position.x, maximum.position.x)
                XCTAssertEqual(ink.startPoint.x * ink.bounds.width, minimum.position.x, accuracy: 0.001)
                XCTAssertEqual(ink.endPoint.x * ink.bounds.width, maximum.position.x, accuracy: 0.001)
                XCTAssertEqual(colors.first, low.resolvedColor(with: traits).cgColor)
                XCTAssertEqual(colors.last, high.resolvedColor(with: traits).cgColor)
                ruler.select(at: -100, engaged: true, animatePassage: false)
                XCTAssertEqual(highlight.position, minimum.position)
                ruler.select(at: 100, engaged: true, animatePassage: false)
                XCTAssertEqual(highlight.position, maximum.position)
                XCTAssertTrue(strokes.allSatisfy { $0.animation(forKey: "passage") == nil })
            }
        }
    }

    func testEveryDisplayedLevelRoundTripsThroughPhysicalUnitsAndKeepsNeutralExact() {
        for kind in PhotoEditAdjustment.allCases {
            let scale = PhotoAdjustmentScale(kind, recipe: .init())
            for level in -100...100 {
                let physical = scale.physicalValue(at: Double(level))
                XCTAssertEqual(scale.position(for: physical), Double(level), accuracy: 0.000001)
                var recipe = PhotoEditRecipe()
                scale.setLevel(Double(level), in: &recipe)
                XCTAssertTrue(recipe.isValid)
            }
            XCTAssertEqual(scale.physicalValue(at: 0), 0)
        }
        let exposure = PhotoAdjustmentScale(.exposure, recipe: .init())
        XCTAssertEqual(exposure.physicalValue(at: 10), 0.1, accuracy: 0.000001)
        XCTAssertEqual(exposure.physicalValue(at: -100), -1)
        XCTAssertEqual(exposure.physicalValue(at: 100), 1)
    }

    func testOldWideGradesKeepTheirLookAndDialCalibrationAfterSaving() throws {
        for (kind, startingValue) in [(PhotoEditAdjustment.exposure, 2.1), (.tint, -73)] {
            var edit = PhotoEditRecipe()
            edit[keyPath: kind.recipeKey] = startingValue
            let scale = PhotoAdjustmentScale(kind, recipe: edit)
            XCTAssertTrue(scale.extended)
            XCTAssertEqual(scale.physicalValue(at: scale.position(for: startingValue)), startingValue, accuracy: 0.000001)
            // Move back into the ordinary range and reopen, keeping the same dial position.
            scale.setLevel(12, in: &edit)
            let data = try PhotoEditSession.Adjustment(recipe: edit, hasCameraOriginal: false).encoded()
            XCTAssertEqual(data.formatVersion, "6")
            let reopened = try XCTUnwrap(PhotoEditSession.Adjustment.decode(data))
            let restored = PhotoAdjustmentScale(kind, recipe: reopened.recipe)
            XCTAssertEqual(restored.position(for: reopened.recipe[keyPath: kind.recipeKey]), 12, accuracy: 0.000001)
        }
    }

    func testWarmthEndpointsCanReopenFromPhotoKitAdjustmentData() throws {
        let scale = PhotoAdjustmentScale(.temperature, recipe: .init())
        for level in [-100.0, 100.0] {
            var recipe = PhotoEditRecipe()
            scale.setLevel(level, in: &recipe)
            let data = try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
            XCTAssertEqual(data.formatVersion, "6")
            let restored = try XCTUnwrap(PhotoEditSession.Adjustment.decode(data))
            XCTAssertEqual(restored.recipe, recipe)
            XCTAssertEqual(scale.position(for: restored.recipe.temperatureOffset), level, accuracy: 0.000001)
        }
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
        var initial = PhotoEditCrop(aspect: .original)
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

    func testFreeformAndLockedEdgesKeepTheOppositeSideInPlace() {
        let size = CGSize(width: 800, height: 600)
        let original = PhotoEditCrop(aspect: .freeform)
        for (edge, delta, expected) in [
            (PhotoCropEdge.top, 70.0, CGRect(x: 0, y: 70, width: 800, height: 530)),
            (.bottom, -70, CGRect(x: 0, y: 0, width: 800, height: 530)),
            (.left, 60, CGRect(x: 60, y: 0, width: 740, height: 600)),
            (.right, -60, CGRect(x: 0, y: 0, width: 740, height: 600))
        ] {
            let rect = original.resizing(edge, by: delta, in: size).selection(in: size)
            XCTAssertEqual(rect.minX, expected.minX, accuracy: 0.00001)
            XCTAssertEqual(rect.minY, expected.minY, accuracy: 0.00001)
            XCTAssertEqual(rect.width, expected.width, accuracy: 0.00001)
            XCTAssertEqual(rect.height, expected.height, accuracy: 0.00001)
        }
        let square = PhotoEditCrop(aspect: .square)
        let locked = square.resizing(.top, by: 60, in: size).selection(in: size)
        XCTAssertEqual(locked, CGRect(x: 130, y: 60, width: 540, height: 540))
    }

    func testFreeformResizingStopsAtMaximumZoomWithoutMovingOtherEdges() {
        let size = CGSize(width: 1000, height: 1000)
        var crop = PhotoEditCrop()
        crop.aspect = .freeform
        crop.zoom = 4
        for ratio in [2.5, 0.4] {
            crop.freeRatio = ratio
            let frame = crop.selection(in: size)
            for edge: PhotoCropEdge in ratio > 1 ? [.left, .right] : [.top, .bottom] {
                let delta: CGFloat = edge == .left || edge == .top ? 125 : -125
                XCTAssertEqual(crop.resizing(edge, by: delta, in: size).selection(in: size), frame)
            }
            let corner = crop.resizing(.bottomRight, translation: CGSize(width: -50, height: -50), in: size)
            XCTAssertEqual(corner.selection(in: size), frame)
        }
    }

    func testPerspectivePersistsAndChangesPixelsWithoutExposingTransparentCorners() throws {
        let bounds = CGRect(x: 0, y: 0, width: 96, height: 64)
        let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 96, y: 64),
            "inputColor0": CIColor.black, "inputColor1": CIColor.white
        ])
        let source = try XCTUnwrap(gradient?.outputImage).cropped(to: bounds)
        let context = CIContext()
        func bytes(_ recipe: PhotoEditRecipe) throws -> [UInt8] {
            let output = try PhotoEditRender(recipe, films: []).apply(to: source)
            XCTAssertEqual(output.extent, bounds)
            var rgba = [UInt8](repeating: 0, count: 96 * 64 * 4)
            context.render(output, toBitmap: &rgba, rowBytes: 96 * 4, bounds: bounds,
                           format: .RGBA8, colorSpace: FilmImagePipeline.colorSpace)
            return rgba
        }
        let neutral = try bytes(.init())
        for (h, v) in [(0.0, 30.0), (-30, 0), (30, -30), (-30, 30)] {
            var recipe = PhotoEditRecipe()
            recipe.crop.horizontalPerspective = h
            recipe.crop.verticalPerspective = v
            let buffer = try bytes(recipe)
            XCTAssertNotEqual(neutral, buffer)
            for i in [0, 95, 63 * 96, 64 * 96 - 1] { XCTAssertGreaterThan(buffer[i * 4 + 3], 251) }
            let saved = try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
            XCTAssertEqual(saved.formatVersion, "7")
            XCTAssertEqual(PhotoEditSession.Adjustment.decode(saved)?.recipe, recipe)
            recipe.crop.rotateLeft()
            XCTAssertEqual(recipe.crop.horizontalPerspective, v)
            XCTAssertEqual(recipe.crop.verticalPerspective, -h)
            recipe.crop.flipHorizontally()
            XCTAssertEqual(recipe.crop.horizontalPerspective, -v)
            recipe.crop.verticalPerspective = 31
            XCTAssertFalse(recipe.isValid)
        }
    }

    func testSwitchingTheLockWithoutMovingAnEdgeDoesNotRequireSaving() {
        let size = CGSize(width: 800, height: 600)
        var edit = PhotoEditRecipe()
        edit.crop.changeAspect(to: .freeform, in: size)
        XCTAssertTrue(edit.matchesEdits(in: .init(), cropSize: size))
        edit.crop = edit.crop.resizing(.right, by: -60, in: size)
        XCTAssertFalse(edit.matchesEdits(in: .init(), cropSize: size))
    }

    func testDisabledPerspectiveIsRestorableAndFollowsThePhotoOnRotation() throws {
        var edit = PhotoEditRecipe()
        edit.crop.verticalPerspective = 12
        edit.crop.disabledAxes = [.vertical]
        let data = try PhotoEditSession.Adjustment(recipe: edit, hasCameraOriginal: false).encoded()
        let reopened = try XCTUnwrap(PhotoEditSession.Adjustment.decode(data)).recipe
        XCTAssertEqual(reopened, edit)
        XCTAssertEqual(reopened.appliedRecipe, .init())
        edit.crop.rotateLeft()
        XCTAssertEqual(edit.crop.disabledAxes, [.horizontal])
        XCTAssertEqual(edit.appliedRecipe.crop.horizontalPerspective, 0)
        edit.crop.disabledAxes.removeAll()
        XCTAssertEqual(edit.appliedRecipe.crop.horizontalPerspective, 12)
    }

    func testPresetChangesKeepTheSubjectScaleWhenReturningFromSquare() {
        let size = CGSize(width: 900, height: 600), viewport = CGSize(width: 400, height: 520)
        var crop = PhotoEditCrop()
        crop.changeAspect(to: .square, in: size, viewport: viewport)
        let square = crop.selection(in: size)
        crop.changeAspect(to: .original, in: size, viewport: viewport)
        XCTAssertEqual(crop.selection(in: size), CGRect(x: 150, y: 100, width: 600, height: 400))
        crop.changeAspect(to: .square, in: size, viewport: viewport)
        XCTAssertEqual(crop.selection(in: size), square)
    }

    func testPortraitPresetsSurviveQuarterTurnsAndPhotoKitRoundTrip() throws {
        var recipe = PhotoEditRecipe()
        let size = CGSize(width: 900, height: 600)
        recipe.crop.changeAspect(to: .threeTwo, in: size, ratio: 2.0 / 3)
        let portrait = recipe.crop.selection(in: size)
        XCTAssertEqual(portrait, CGRect(x: 250, y: 0, width: 400, height: 600))
        recipe.crop.rotateLeft()
        let rotated = recipe.crop.selection(in: CGSize(width: 600, height: 900))
        XCTAssertEqual(rotated, CGRect(x: 0, y: 250, width: 600, height: 400))
        let data = try PhotoEditSession.Adjustment(recipe: recipe, hasCameraOriginal: false).encoded()
        XCTAssertEqual(PhotoEditSession.Adjustment.decode(data)?.recipe, recipe)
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
        let tintScale = PhotoAdjustmentScale(.tint, recipe: .init())
        let magenta = try pixel(.init(tint: tintScale.physicalValue(at: 100)))
        let green = try pixel(.init(tint: tintScale.physicalValue(at: -100)))
        XCTAssertGreaterThan(magenta[0], green[0])
        XCTAssertLessThan(magenta[1], green[1])
        XCTAssertGreaterThan(magenta[2], green[2])
        XCTAssertThrowsError(try PhotoEditRender(.init(temperatureOffset: 1001), films: []))
        XCTAssertThrowsError(try PhotoEditRender(.init(exposure: 3.1), films: []))
        var edit = PhotoEditRecipe()
        edit.crop.straighten = 30
        edit.crop.flipped = true
        let straightened = try PhotoEditRender(edit, films: []).apply(to: source)
        XCTAssertEqual(straightened.extent, source.extent)
        XCTAssertEqual(try pixel(edit)[3], 255)
    }

}
