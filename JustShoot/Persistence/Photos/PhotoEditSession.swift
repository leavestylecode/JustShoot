import CoreImage
@preconcurrency import Photos
import UniformTypeIdentifiers
import os

/// A session owns one PhotoKit input, including the base version against which its adjustments apply.
actor PhotoEditSession {
    static let identifier = "com.justshoot.photo-edit"
    private let input: PHContentEditingInput
    private let asset: PHAsset
    private let films: [FilmSource]
    private let captureLook: PhotoFilmLook?
    private let baseIsOriginal: Bool?
    private let restoredLUT: CubeLUT?
    private let filmSnapshot: PhotoEditFilmSnapshot?
    nonisolated let savedFilmName: String?
    private static let geometryContext = CIContext(options: [.cacheIntermediates: false, .highQualityDownsample: true])
    private var cameraPreview: CGImage?
    nonisolated let hasCameraOriginal: Bool
    private var asShotPreview: CGImage?
    private var cropPreviewGrade: (recipe: PhotoEditRecipe, image: CIImage)?
    private var previewRender: PhotoEditRender?
    // The mutable Core Image filter stays on this session's serial executor.
    private var previewLUTFilter: FilmImagePipeline.LUTFilter?
    nonisolated let initialRecipe: PhotoEditRecipe

    private init(asset: PHAsset, input: PHContentEditingInput, edit: Adjustment?, films: [FilmSource],
                 hasCameraOriginal: Bool, captureLook: PhotoFilmLook?, baseIsOriginal: Bool?, restoredLUT: CubeLUT?) {
        self.baseIsOriginal = baseIsOriginal
        self.restoredLUT = restoredLUT
        self.filmSnapshot = edit?.filmSnapshot
        self.savedFilmName = edit?.filmName
        self.captureLook = captureLook
        self.hasCameraOriginal = hasCameraOriginal
        self.asset = asset
        self.input = input
        self.initialRecipe = edit?.recipe ?? .init()
        self.films = films
    }

    static func open(id: String, films: [FilmSource]) async throws -> PhotoEditSession {
        try await PhotoLibrary.ensureAuthorized()
        guard let asset = AssetImageLoader.shared.asset(id: id), asset.canPerform(.content) else { throw PhotoEditError.unavailable }
        // Returning false asks Photos for the previous editor's rendered version.
        // Remember that provenance even though the resulting input omits adjustmentData.
        let sawPriorEdit = OSAllocatedUnfairLock(initialState: false)
        let first = try await DeferredPhotoEditingRequest.input(for: asset) { data in
            sawPriorEdit.withLock { $0 = true }
            return isCaptureAdjustment(data) || Adjustment.recognizes(data)
        }
        let capture = first.adjustmentData.map(isCaptureAdjustment) == true
        var edit = Adjustment.decode(first.adjustmentData)
        var restoredLUT: CubeLUT?
        // Validate and inflate the saved table off the PhotoKit callback queue, once per session.
        do { restoredLUT = try edit?.resolveFilm(in: films) }
        catch { edit = nil }
        let needsRenderedBase = first.adjustmentData != nil && edit == nil
        let input = needsRenderedBase ? try await DeferredPhotoEditingRequest.input(for: asset) : first
        let captureLook = capture ? capturedLook(first.adjustmentData) : edit?.captureLook
        guard input.fullSizeImageURL != nil else { throw PhotoEditError.render }
        let baseIsOriginal: Bool?
        if let edit { baseIsOriginal = edit.hasCameraOriginal ? false : edit.baseIsOriginal }
        else {
            let hasRenderedBase = PHAssetResource.assetResources(for: asset).contains {
                [.adjustmentData, .adjustmentBasePhoto, .fullSizePhoto, .fullSizePairedVideo].contains($0.type)
            }
            baseIsOriginal = !capture && !sawPriorEdit.withLock { $0 } && !hasRenderedBase
        }
        try Task.checkCancellation()
        return PhotoEditSession(asset: asset, input: input, edit: edit, films: films,
            hasCameraOriginal: capture || edit?.hasCameraOriginal == true, captureLook: captureLook,
            baseIsOriginal: baseIsOriginal, restoredLUT: restoredLUT)
    }

    private static func isCaptureAdjustment(_ data: PHAdjustmentData) -> Bool {
        data.formatIdentifier == "com.justshoot.film" && data.formatVersion == "1"
    }

    private static func capturedLook(_ data: PHAdjustmentData?) -> PhotoFilmLook? {
        guard let data, isCaptureAdjustment(data),
              let recipe = try? JSONDecoder().decode(CaptureRecipe.self, from: data.data) else { return nil }
        return PhotoFilmLook(capture: recipe)
    }

    static func lookAdjustment(_ data: PHAdjustmentData) -> PhotoLookAdjustment? {
        if var edit = Adjustment.decode(data) {
            edit.filmSnapshot = nil
            return .edit(edit)
        }
        return capturedLook(data).map(PhotoLookAdjustment.capture)
    }

    private func cameraData() async throws -> Data {
        guard hasCameraOriginal,
              let data = await AssetImageLoader.shared.imageData(id: asset.localIdentifier, original: true, timeout: 120)
        else { throw PhotoEditError.render }
        try Task.checkCancellation()
        return data
    }

    struct Preview: Sendable {
        let image: CGImage
        let sourceSize: CGSize
    }

    private func basePreview(useCameraOriginal: Bool) async throws -> CGImage {
        if !useCameraOriginal {
            if let asShotPreview { return asShotPreview }
            guard let url = input.fullSizeImageURL,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = ImageLoader.downsample(source, maxPixel: 1440, displayOrientation: input.fullSizeImageOrientation) else { throw PhotoEditError.render }
            asShotPreview = image
            return image
        }
        if let cameraPreview { return cameraPreview }
        let data = try await cameraData()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let small = ImageLoader.downsample(source, maxPixel: 1440) else { throw PhotoEditError.render }
        cameraPreview = small
        return small
    }

    private func render(for recipe: PhotoEditRecipe, reusing previous: PhotoEditRender? = nil) throws -> PhotoEditRender {
        try PhotoEditRender(recipe, films: films, restoredLUT: recipe.filmID == initialRecipe.filmID ? restoredLUT : nil,
                            reusing: previous)
    }

    func preview(_ recipe: PhotoEditRecipe, cropping: Bool = false) async throws -> Preview {
        if !cropping { cropPreviewGrade = nil }
        try Task.checkCancellation()
        let base = try await basePreview(useCameraOriginal: recipe.useCameraOriginal)
        try Task.checkCancellation()
        let sourceSize = CGSize(width: base.width, height: base.height)
        if recipe.appliedRecipe == PhotoEditRecipe() { return Preview(image: base, sourceSize: sourceSize) }
        let render = try render(for: recipe, reusing: previewRender)
        if previewRender?.recipe.filmID != recipe.filmID {
            previewLUTFilter = render.lut.flatMap(FilmImagePipeline.LUTFilter.init(lut:))
        }
        previewRender = render
        let image: CIImage
        if cropping {
            var grade = render.recipe
            grade.crop = .init()
            if cropPreviewGrade?.recipe != grade {
                let graded = try render.graded(CIImage(cgImage: base), lutFilter: previewLUTFilter)
                cropPreviewGrade = (grade, graded.insertingIntermediate(cache: true))
            }
            guard let cropPreviewGrade else { throw PhotoEditError.render }
            image = try render.framed(cropPreviewGrade.image)
        } else {
            image = try render.apply(to: CIImage(cgImage: base), lutFilter: previewLUTFilter)
        }
        try Task.checkCancellation()
        let color = outputColor(for: render, source: base.colorSpace)
        let context = render.hasColorEdits ? FilmProcessor.shared.renderingContext() : Self.geometryContext
        guard let result = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: color) else {
            throw PhotoEditError.render
        }
        return Preview(image: result, sourceSize: sourceSize)
    }

    func save(_ recipe: PhotoEditRecipe) async throws {
        if recipe == .init(), try await prepareForOriginalRevert() {
            try await commit(nil)
            return
        }
        let render = try render(for: recipe, reusing: previewRender)
        let output = PHContentEditingOutput(contentEditingInput: input)
        if asset.mediaSubtypes.contains(.photoLive) {
            guard let live = PHLivePhotoEditingContext(livePhotoEditingInput: input) else { throw PhotoEditError.render }
            let orientation = live.orientation
            live.frameProcessor = { frame, error in
                do {
                    // PhotoKit retains the frame orientation on output. Crop in display coordinates first.
                    let upright = frame.image.oriented(orientation)
                    let inverse: CGImagePropertyOrientation = orientation == .right ? .left : orientation == .left ? .right : orientation
                    return try render.apply(to: upright).oriented(inverse)
                } catch let failure {
                    error?.pointee = failure as NSError
                    return nil
                }
            }
            try await live.saveLivePhoto(to: output, options: nil)
        } else {
            try await writeStill(recipe, render: render, to: output)
        }
        let filmName = recipe.filmID == initialRecipe.filmID ? savedFilmName : nil
        var adjustment = Adjustment(recipe: recipe, hasCameraOriginal: hasCameraOriginal,
            filmName: filmName ?? films.first { $0.id == recipe.filmID }?.displayName,
            captureLook: captureLook, baseIsOriginal: baseIsOriginal)
        if let id = recipe.filmID.flatMap(UUID.init(uuidString:)), let lut = render.lut {
            if recipe.filmID == initialRecipe.filmID { adjustment.filmSnapshot = filmSnapshot }
            try adjustment.preserveFilm(lut, id: id)
        }
        output.adjustmentData = try adjustment.encoded()
        try await commit(output)
    }

    private func outputColor(for render: PhotoEditRender, source: CGColorSpace?) -> CGColorSpace {
        if !render.hasColorEdits, let source, source.model == .rgb, source.supportsOutput { return source }
        return FilmImagePipeline.colorSpace
    }

    private func writeStill(_ recipe: PhotoEditRecipe, render: PhotoEditRender, to output: PHContentEditingOutput) async throws {
        let data: Data
        if recipe.useCameraOriginal { data = try await cameraData() }
        else {
            guard let url = input.fullSizeImageURL else { throw PhotoEditError.render }
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        }
        guard let file = CGImageSourceCreateWithData(data as CFData, nil) else { throw PhotoEditError.render }
        let propertiesFromFile = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [String: Any] ?? [:]
        let fileOrientation = (propertiesFromFile[kCGImagePropertyOrientation as String] as? NSNumber)?.int32Value ?? 1
        let orientation = recipe.useCameraOriginal || !(1...8).contains(input.fullSizeImageOrientation)
            ? fileOrientation : input.fullSizeImageOrientation
        if !render.hasColorEdits, render.recipe.crop == .init(), let typeID = CGImageSourceGetType(file), let type = UTType(typeID as String),
           output.supportedRenderedContentTypes.contains(type), orientation == fileOrientation {
            try data.write(to: output.renderedContentURL(for: type), options: .atomic)
            return
        }
        let decoded = render.hasColorEdits ? FilmImagePipeline.decodePhoto(data) :
            CIImage(data: data, options: [.expandToHDR: false, .toneMapHDRtoSDR: false, .applyOrientationProperty: false])
        guard let decoded else { throw PhotoEditError.render }
        let color = outputColor(for: render, source: decoded.colorSpace)
        var properties = propertiesFromFile
        let source = decoded.oriented(forExifOrientation: orientation)
        let grade = try render.graded(source)
        let image = try render.framed(grade)
        properties[kCGImagePropertyOrientation as String] = 1
        var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        properties[kCGImagePropertyTIFFDictionary as String] = tiff
        var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifPixelXDimension as String] = Int(image.extent.width)
        exif[kCGImagePropertyExifPixelYDimension as String] = Int(image.extent.height)
        exif[kCGImagePropertyExifColorSpace as String] = color == FilmImagePipeline.colorSpace ? 1 : 0xFFFF
        properties[kCGImagePropertyExifDictionary as String] = exif
        properties[kCGImagePropertyPixelWidth as String] = Int(image.extent.width)
        properties[kCGImagePropertyPixelHeight as String] = Int(image.extent.height)
        let tagged = image.settingProperties(properties)
        let context = render.hasColorEdits ? FilmProcessor.shared.renderingContext() : Self.geometryContext
        var options: [CIImageRepresentationOption: Any] = [:]
        if #available(iOS 18, *), let hdr = FilmHDRHighlights.applyingNativeGainMap(from: data, to: grade,
            orientedSourceExtent: source.extent, exifOrientation: orientation) {
            options[.hdrImage] = try render.framed(hdr)
        }
        if output.supportedRenderedContentTypes.contains(.heic),
           let encoded = try? context.heif10Representation(of: tagged, colorSpace: color, options: options) {
            try encoded.write(to: output.renderedContentURL(for: .heic), options: .atomic)
        } else {
            try context.writeJPEGRepresentation(of: tagged, to: output.renderedContentURL, colorSpace: color,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.95])
        }
    }

    private func prepareForOriginalRevert() async throws -> Bool {
        guard baseIsOriginal != false else { return false }
        let resources = PHAssetResource.assetResources(for: asset)
        let originals = resources.filter { [.photo, .alternatePhoto, .pairedVideo].contains($0.type) }
        if baseIsOriginal == true {
            // PhotoKit requires every original, including Live Photo motion, to be local before a revert.
            guard !originals.isEmpty else { return false }
            for resource in originals { try await Self.read(resource) }
            return true
        }

        // Older recipes do not record provenance. Only a single still with matching
        // file bytes and display orientation can safely lose its adjustment record.
        guard !hasCameraOriginal, !asset.mediaSubtypes.contains(.photoLive),
              !resources.contains(where: { $0.type == .adjustmentBasePhoto }),
              originals.count == 1, let original = originals.first, original.type == .photo,
              let url = input.fullSizeImageURL, let file = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        let properties = CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
        guard orientation == input.fullSizeImageOrientation else { return false }
        let base = try Data(contentsOf: url, options: .mappedIfSafe)
        let matched = OSAllocatedUnfairLock(initialState: Optional(0))
        try await Self.read(original) { chunk in
            matched.withLock { offset in
                guard let start = offset, chunk.count <= base.count - start,
                      base[start..<(start + chunk.count)].elementsEqual(chunk) else { offset = nil; return }
                offset = start + chunk.count
            }
        }
        return matched.withLock { $0 == base.count }
    }

    private static func read(_ resource: PHAssetResource, receive: @escaping @Sendable (Data) -> Void = { _ in }) async throws {
        try Task.checkCancellation()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let request = OSAllocatedUnfairLock<PHAssetResourceDataRequestID?>(initialState: nil)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let id = PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: receive) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
                request.withLock { $0 = id }
                if Task.isCancelled { PHAssetResourceManager.default().cancelDataRequest(id) }
            }
        } onCancel: {
            if let id = request.withLock({ $0 }) { PHAssetResourceManager.default().cancelDataRequest(id) }
        }
        try Task.checkCancellation()
    }

    private func commit(_ output: PHContentEditingOutput?) async throws {
        guard let latest = AssetImageLoader.shared.asset(id: asset.localIdentifier),
              latest.modificationDate == asset.modificationDate else { throw PhotoEditError.changed }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            let change = PHAssetChangeRequest(for: latest)
            if let output { change.contentEditingOutput = output }
            else { change.revertAssetContentToOriginal() }
        }
    }
}

enum PhotoLookAdjustment: Sendable {
    case capture(PhotoFilmLook)
    case edit(PhotoEditSession.Adjustment)

    /// A crop-only edit keeps the captured color. A camera-original edit replaces it.
    func looks(asShot: PhotoFilmLook) -> (capture: PhotoFilmLook?, edit: PhotoFilmLook?) {
        switch self {
        case .capture(var look):
            look.curve = look.curve ?? asShot.curve
            return (look, nil)
        case .edit(let adjustment):
            var base = adjustment.captureLook ?? asShot
            base.curve = base.curve ?? asShot.curve
            let recipe = adjustment.recipe
            guard recipe.useCameraOriginal || recipe.filmID != nil || recipe.curve != .preset(.none)
            else { return (base, nil) }
            let edit = PhotoFilmLook(filmID: recipe.filmID, filmName: adjustment.filmName,
                                     curve: recipe.curve, intensity: recipe.intensity)
            return (recipe.useCameraOriginal || !base.hasRecord ? nil : base, edit)
        }
    }
}
