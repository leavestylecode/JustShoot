import CoreImage
import CoreImage.CIFilterBuiltins

enum PhotoEditCurve: Codable, Hashable, Sendable {
    case preset(CurvePreset)
    case custom(CustomFilmCurve)

    // Catalog metadata can change while the photographed control points stay identical.
    func hasSameVersion(as other: Self) -> Bool {
        switch (self, other) {
        case let (.preset(lhs), .preset(rhs)): lhs == rhs
        case let (.custom(lhs), .custom(rhs)):
            lhs.id == rhs.id && lhs.masterPoints == rhs.masterPoints && lhs.redPoints == rhs.redPoints &&
                lhs.greenPoints == rhs.greenPoints && lhs.bluePoints == rhs.bluePoints
        default: false
        }
    }

    var resolved: FilmCurve {
        switch self {
        case .preset(let preset): .builtIn(preset)
        case .custom(let definition): .custom(definition)
        }
    }

    var label: String {
        switch self {
        case .preset(let preset): preset.displayName
        case .custom(let definition): definition.name
        }
    }
}

enum PhotoEditAdjustment: String, CaseIterable, Codable, Sendable {
    case exposure, temperature, tint

    var recipeKey: WritableKeyPath<PhotoEditRecipe, Double> {
        switch self {
        case .exposure: \.exposure
        case .temperature: \.temperatureOffset
        case .tint: \.tint
        }
    }
}

/// The editor uses integer positions; PhotoKit recipes retain the actual rendering parameters.
struct PhotoAdjustmentScale: Equatable {
    let kind: PhotoEditAdjustment
    let extended: Bool

    init(_ kind: PhotoEditAdjustment, recipe: PhotoEditRecipe) {
        self.kind = kind
        let stored = abs(recipe[keyPath: kind.recipeKey])
        switch kind {
        case .exposure: extended = stored > 1 || recipe.extendedScales.contains(kind)
        case .tint: extended = stored > 30 || recipe.extendedScales.contains(kind)
        case .temperature: extended = recipe.extendedScales.contains(.temperature)
        }
    }

    // Equal shifts in reciprocal megakelvin give comparable warm and cool changes.
    private static let neutralKelvin = 6500.0
    private static let neutralMired = 1_000_000 / neutralKelvin
    static func temperatureOffset(at level: Double, extended: Bool = false) -> Double {
        1_000_000 / (neutralMired - level * (extended ? 0.25 : 0.2)) - neutralKelvin
    }

    func physicalValue(at level: Double) -> Double {
        let level = min(100, max(-100, level))
        switch kind {
        case .exposure: return level / 100 * (extended ? 3 : 1)
        case .temperature: return Self.temperatureOffset(at: level, extended: extended)
        // Core Image's target-neutral tint is green-positive. The dial is magenta-positive.
        case .tint: return -level / 100 * (extended ? 100 : 30)
        }
    }

    func position(for physical: Double) -> Double {
        let level: Double
        switch kind {
        case .exposure: level = physical / (extended ? 3 : 1) * 100
        case .temperature: level = (Self.neutralMired - 1_000_000 / (Self.neutralKelvin + physical)) / (extended ? 0.25 : 0.2)
        case .tint: level = -physical / (extended ? 100 : 30) * 100
        }
        return min(100, max(-100, level))
    }

    func setLevel(_ level: Double, in recipe: inout PhotoEditRecipe) {
        if extended { recipe.extendedScales.insert(kind) }
        recipe[keyPath: kind.recipeKey] = physicalValue(at: level)
        recipe.disabledAdjustments.remove(kind)
    }
}

struct PhotoEditRecipe: Codable, Hashable, Sendable {
    static let defaultIntensity = 1.0
    var useCameraOriginal = false
    var filmID: String?
    var intensity = Self.defaultIntensity
    var curve = PhotoEditCurve.preset(.none)
    var crop = PhotoEditCrop()
    // Saved hue rotations remain part of the render when reopening an older edit.
    var hue = 0.0
    var temperatureOffset = 0.0
    var tint = 0.0
    var exposure = 0.0
    // Reproduce the saved pre-v4 grade before applying any new EV adjustment.
    var legacyExposure = 0.0
    // Preserve the dial calibration when a historical grade exceeds the ordinary editing range.
    var extendedScales: Set<PhotoEditAdjustment> = []
    var disabledAdjustments: Set<PhotoEditAdjustment> = []

    mutating func selectFilm(_ id: String, saved: Self, capture: Self?, hasCameraOriginal: Bool) {
        filmID = id
        if id == saved.filmID {
            intensity = saved.intensity
            useCameraOriginal = saved.useCameraOriginal
        } else {
            intensity = capture?.intensity ?? Self.defaultIntensity
            useCameraOriginal = hasCameraOriginal
        }
    }

    func matchesEdits(in other: Self, cropSize: CGSize? = nil) -> Bool {
        guard curve.hasSameVersion(as: other.curve), crop.matchesFraming(of: other.crop, in: cropSize) else { return false }
        var comparable = self
        comparable.curve = other.curve
        comparable.crop = other.crop
        return comparable == other
    }

    func usesSameCaptureLUT(as other: Self) -> Bool {
        filmID == other.filmID && curve == other.curve &&
            temperatureOffset == other.temperatureOffset && tint == other.tint
    }

    /// The switches retain their dial values in Photos, while the renderer sees only active edits.
    var appliedRecipe: Self {
        guard !disabledAdjustments.isEmpty || !extendedScales.isEmpty || !crop.disabledAxes.isEmpty else { return self }
        var applied = self
        for kind in disabledAdjustments { applied[keyPath: kind.recipeKey] = 0 }
        for axis in crop.disabledAxes { applied.crop[keyPath: axis.key] = 0 }
        applied.crop.disabledAxes.removeAll()
        applied.disabledAdjustments.removeAll()
        applied.extendedScales.removeAll()
        return applied
    }
}

extension PhotoEditRecipe {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        useCameraOriginal = try values.decode(Bool.self, forKey: .useCameraOriginal)
        filmID = try values.decodeIfPresent(String.self, forKey: .filmID)
        intensity = try values.decode(Double.self, forKey: .intensity)
        curve = try values.decode(PhotoEditCurve.self, forKey: .curve)
        crop = try values.decode(PhotoEditCrop.self, forKey: .crop)
        hue = try values.decodeIfPresent(Double.self, forKey: .hue) ?? 0
        temperatureOffset = try values.decodeIfPresent(Double.self, forKey: .temperatureOffset) ?? 0
        tint = try values.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        exposure = try values.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        extendedScales = try values.decodeIfPresent(Set<PhotoEditAdjustment>.self, forKey: .extendedScales) ?? []
        disabledAdjustments = try values.decodeIfPresent(Set<PhotoEditAdjustment>.self, forKey: .disabledAdjustments) ?? []
        legacyExposure = try values.decodeIfPresent(Double.self, forKey: .legacyExposure) ?? 0
    }
}

extension CaptureRecipe {
    var editorBaseline: PhotoEditRecipe {
        var draft = PhotoEditRecipe(useCameraOriginal: true, filmID: PhotoFilmLook(capture: self).customID?.uuidString ?? filterName,
                                    intensity: Double(resolvedLUTIntensity), curve: curve ?? .preset(.none))
        if let colorAdjustment {
            draft.temperatureOffset = Double(colorAdjustment.temperature - colorAdjustment.reference.temperature)
            draft.tint = Double(colorAdjustment.reference.tint - colorAdjustment.tint)
        }
        draft.extendedScales.insert(.temperature)
        return draft
    }
}

/// The prepared table has the same WB and curve composition as the shutter.
/// Independent post-exposure and framing operations remain outside that table.
struct PhotoCaptureGrade: Sendable {
    let lut: CubeLUT
    let resource: PhotoFilmResource?
    let profile: FilmRenderProfile
    let gain: SIMD3<Float>
    let seed: UInt32
    var photoTime: Double? = nil

    var stillSeed: UInt32 {
        photoTime.map { FilmGrainRenderer.temporalSeed(base: seed, seconds: $0) } ?? seed
    }
}

/// Both the working preview and PhotoKit output apply the same graph at their own resolution.
struct PhotoEditRender: Sendable {
    private static let linearSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    let recipe: PhotoEditRecipe
    let lut: CubeLUT?
    private let curveData: Data?
    let captureGrade: PhotoCaptureGrade?

    init(_ recipe: PhotoEditRecipe, films: [FilmSource], restoredLUT: CubeLUT? = nil, reusing previous: Self? = nil, captureGrade: PhotoCaptureGrade? = nil) throws {
        guard recipe.isValid else { throw PhotoEditError.render }
        self.recipe = recipe.appliedRecipe
        self.captureGrade = captureGrade
        if let captureGrade {
            lut = captureGrade.lut
            curveData = nil
            return
        }
        if let previous, previous.recipe.filmID == recipe.filmID {
            lut = previous.lut
        } else if let restoredLUT {
            lut = restoredLUT
        } else if let id = recipe.filmID {
            guard let source = films.first(where: { $0.id == id }) else { throw CubeLUT.ParseError.malformed }
            lut = try FilmProcessor.shared.loadLUT(source: source)
        } else {
            lut = nil
        }
        if let previous, previous.recipe.curve == recipe.curve {
            curveData = previous.curveData
        } else {
            let curve = recipe.curve.resolved
            curveData = curve.isNeutral ? nil : curve.previewData.interleavedRGBData
        }
    }

    var hasColorEdits: Bool {
        captureGrade != nil || recipe.legacyExposure != 0 || recipe.exposure != 0 || recipe.temperatureOffset != 0 ||
            recipe.tint != 0 || recipe.hue != 0 || (lut != nil && recipe.intensity != 0) || curveData != nil
    }

    func apply(to input: CIImage, lutFilter: FilmImagePipeline.LUTFilter? = nil) throws -> CIImage {
        try framed(graded(input, lutFilter: lutFilter))
    }

    func graded(_ input: CIImage, lutFilter: FilmImagePipeline.LUTFilter? = nil, grainSeed: UInt32? = nil) throws -> CIImage {
        var image = input
        if recipe.legacyExposure != 0 {
            image = image.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: recipe.legacyExposure])
        }
        if recipe.exposure != 0 {
            // EV scales linear light by 2^EV. Still images and Live Photo frames can
            // evaluate this graph in different working color spaces.
            guard let linear = image.matchedFromWorkingSpace(to: Self.linearSpace),
                  let adjusted = linear.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: recipe.exposure])
                    .matchedToWorkingSpace(from: Self.linearSpace) else { throw PhotoEditError.render }
            image = adjusted
        }
        if let grade = captureGrade {
            guard let stages = FilmImagePipeline.stages(for: image, lut: lutFilter == nil ? grade.lut : nil,
                lutFilter: lutFilter, lutIntensity: recipe.filmID == nil ? 1 : Float(recipe.intensity),
                chromaticGain: grade.gain, protectChromaticHighlights: grade.profile.effectiveChromatic.protectsHighlights,
                optics: grade.profile.optics, grain: grade.profile.grain, grainSeed: grainSeed ?? grade.stillSeed)
            else { throw PhotoEditError.render }
            return stages.final
        }
        if recipe.temperatureOffset != 0 || recipe.tint != 0 {
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + recipe.temperatureOffset, y: 0),
                "inputTargetNeutral": CIVector(x: 6500, y: recipe.tint)
            ])
        }
        if recipe.hue != 0 {
            image = image.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: recipe.hue * .pi / 180])
        }
        if let lut, recipe.intensity != 0 {
            guard let stages = FilmImagePipeline.stages(for: image, lut: lutFilter == nil ? lut : nil,
                lutFilter: lutFilter, lutIntensity: Float(recipe.intensity),
                chromaticGain: .one, optics: .disabled, grain: .disabled, grainSeed: 1) else { throw PhotoEditError.render }
            image = stages.final
        }
        if let curveData {
            let filter = CIFilter.colorCurves()
            filter.inputImage = image
            filter.colorSpace = FilmImagePipeline.colorSpace
            filter.curvesData = curveData
            guard let output = filter.outputImage else { throw PhotoEditError.render }
            image = output
        }
        return image
    }

    func framed(_ input: CIImage) throws -> CIImage {
        let rotations: [CGImagePropertyOrientation] = [.up, .left, .down, .right]
        var image = input.oriented(rotations[recipe.crop.turns])
        if recipe.crop.flipped { image = image.oriented(.upMirrored) }
        if recipe.crop.straighten != 0 {
            image = image.applyingFilter("CIStraightenFilter",
                parameters: [kCIInputAngleKey: recipe.crop.straighten * .pi / 180])
                .cropped(to: image.extent)
        }
        if recipe.crop.horizontalPerspective != 0 || recipe.crop.verticalPerspective != 0 {
            let extent = image.extent
            let yaw = recipe.crop.horizontalPerspective * .pi / 180
            let pitch = recipe.crop.verticalPerspective * .pi / 180
            // Model camera tilt in image coordinates, using a constant diagonal field of view.
            // Normalizing by the diagonal keeps the vanishing line outside even a panorama.
            let focalLength = hypot(extent.width, extent.height) / 0.9
            let horizontal = -sin(yaw) * extent.width / focalLength
            let vertical = sin(pitch) * extent.height / focalLength
            let cover = max(cos(yaw), cos(pitch)) + abs(horizontal) * cos(yaw) + abs(vertical) * cos(pitch)
            // A small overscan at steeper angles keeps the resampling footprint inside the image.
            let scale = cover + 0.03 * hypot(sin(yaw), sin(pitch))
            func corner(_ x: Double, _ y: Double) -> CGPoint {
                let depth = 1 + horizontal * x + vertical * y
                return CGPoint(x: extent.midX + x * extent.width * scale / (2 * depth * cos(yaw)),
                               y: extent.midY + y * extent.height * scale / (2 * depth * cos(pitch)))
            }
            let warp = CIFilter.perspectiveTransform()
            warp.inputImage = image
            warp.topLeft = corner(-1, 1)
            warp.topRight = corner(1, 1)
            warp.bottomLeft = corner(-1, -1)
            warp.bottomRight = corner(1, -1)
            guard let warped = warp.outputImage else { throw PhotoEditError.render }
            image = warped.cropped(to: extent)
        }
        let rect = recipe.crop.rect(in: image.extent)
        guard !rect.isEmpty else { throw PhotoEditError.render }
        return image.cropped(to: rect).transformed(by: .init(translationX: -rect.minX, y: -rect.minY))
    }
}

enum PhotoEditError: LocalizedError {
    case render, unavailable, changed, unavailableFilm

    var errorDescription: String? {
        switch self {
        case .render: String(localized: "This photo could not be processed.")
        case .unavailable: String(localized: "This photo must finish saving to Photos before it can be edited.")
        case .unavailableFilm: String(localized: "The film used for this photo is unavailable.")
        case .changed: String(localized: "This photo changed in Photos. Reopen the editor to use the latest version.")
        }
    }
}

extension PhotoEditRecipe {
    var isValid: Bool {
        (0..<4).contains(crop.turns) && (1...4).contains(crop.zoom) && (0...1).contains(crop.x)
            && (0...1).contains(crop.y) && (0...1).contains(intensity)
            && (-180...180).contains(hue) && (-100...100).contains(tint)
            && (-3...3).contains(exposure) && (-3...3).contains(legacyExposure)
            && (PhotoAdjustmentScale.temperatureOffset(at: -100, extended: extendedScales.contains(.temperature))...PhotoAdjustmentScale.temperatureOffset(at: 100, extended: extendedScales.contains(.temperature))).contains(temperatureOffset) && (-45...45).contains(crop.straighten)
            && (-30...30).contains(crop.verticalPerspective) && (-30...30).contains(crop.horizontalPerspective)
            && (crop.freeRatio.map { $0.isFinite && $0 > 0 } ?? true)
    }
}
