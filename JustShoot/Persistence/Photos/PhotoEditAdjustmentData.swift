import Photos

extension PhotoEditSession {
    struct Adjustment: Codable {
        var recipe: PhotoEditRecipe
        let hasCameraOriginal: Bool
        var filmName: String? = nil
        var captureLook: PhotoFilmLook? = nil

        var baseIsOriginal: Bool? = nil
        var filmSnapshot: PhotoEditFilmSnapshot? = nil
        var capture: CaptureRecipe? = nil
        var editedFilm: PhotoFilmResource? = nil
        var editedProfile: FilmRenderProfile? = nil

        mutating func preserveFilm(_ cube: CubeLUT, id: UUID) throws {
            guard filmSnapshot == nil else { return }
            filmSnapshot = PhotoEditFilmSnapshot(embedding: cube)
            if filmSnapshot == nil { try CustomLUTFiles.retainTable(cube, id: id) }
        }

        func encoded() throws -> PHAdjustmentData {
            let payload: Data
            let version: String
            if filmSnapshot != nil || capture != nil {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                payload = try encoder.encode(self)
                version = capture == nil ? "8" : "9"
            } else {
                payload = try JSONEncoder().encode(self)
                if recipe.crop.usesExtendedGeometry { version = "7" }
                else if !recipe.extendedScales.isEmpty || abs(recipe.temperatureOffset) > 500 { version = "6" }
                else if !recipe.disabledAdjustments.isEmpty { version = "5" }
                else if recipe.exposure != 0 || recipe.legacyExposure != 0 { version = "4" }
                else { version = recipe.temperatureOffset == 0 ? "2" : "3" }
            }
            // PhotoKit raises an Objective-C exception for oversized data. Check the
            // complete record, including user-supplied film and curve names, first.
            guard payload.count <= 1024 * 1024 else { throw PhotoEditError.render }
            return PHAdjustmentData(formatIdentifier: PhotoEditSession.identifier, formatVersion: version, data: payload)
        }

        static func recognizes(_ data: PHAdjustmentData) -> Bool {
            data.formatIdentifier == PhotoEditSession.identifier && ["1", "2", "3", "4", "5", "6", "7", "8", "9"].contains(data.formatVersion)
        }

        static func decode(_ data: PHAdjustmentData?) -> Self? {
            guard let data, data.formatIdentifier == PhotoEditSession.identifier else { return nil }
            let decoded: Self?
            switch data.formatVersion {
            case "8", "9": decoded = try? PropertyListDecoder().decode(Self.self, from: data.data)
            case "1", "2", "3", "4", "5", "6", "7": decoded = try? JSONDecoder().decode(Self.self, from: data.data)
            default: return nil
            }
            guard var edit = decoded, edit.recipe.isValid,
                  !edit.recipe.useCameraOriginal || edit.hasCameraOriginal,
                  edit.filmSnapshot == nil || edit.recipe.filmID.flatMap(UUID.init(uuidString:)) != nil else { return nil }
            if data.formatVersion == "9" {
                guard edit.capture?.filmResource?.isValid == true, edit.recipe.useCameraOriginal,
                      edit.hasCameraOriginal, edit.recipe.filmID == nil || (edit.editedFilm?.isValid == true && edit.editedProfile != nil)
                else { return nil }
            }
            if ["1", "2", "3"].contains(data.formatVersion) {
                edit.recipe.legacyExposure = edit.recipe.exposure
                edit.recipe.exposure = 0
            }
            return edit
        }

        static func decode(_ data: PHAdjustmentData?, films: [FilmSource]) -> Self? {
            guard let edit = decode(data) else { return nil }
            do { _ = try edit.resolveFilm(in: films); return edit }
            catch { return nil }
        }

        /// A saved table takes precedence over the current catalog. V1–7 referenced
        /// the import by UUID only, so consult the retained file after a deletion.
        func resolveFilm(in films: [FilmSource]) throws -> CubeLUT? {
            if let filmSnapshot { return try filmSnapshot.cube() }
            guard let id = recipe.filmID else { return nil }
            if let film = films.first(where: { $0.id == id }) {
                guard case .custom = film else { return nil }
                if let local = try? FilmProcessor.shared.loadLUT(source: film) { return local }
            }
            guard let uuid = UUID(uuidString: id), let url = CustomLUTFiles.retainedFile(for: uuid)
            else { throw CubeLUT.ParseError.malformed }
            return try FilmProcessor.shared.loadCubeLUTFromFile(url: url, cacheKey: "photo-edit-" + id)
        }
    }
}
