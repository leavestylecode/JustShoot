import Foundation
import SwiftData

extension CaptureJournal {
    /// Called on the capture worker. A crash after stage() can replay the same session
    /// file before or after the original job has reached the photo index.
    func stageLockedPhoto(at url: URL, container: ModelContainer, photo parsed: LockedCameraPhoto? = nil) throws -> CaptureJob? {
        guard let photo = parsed ?? LockedCameraPhoto(url: url), let preset = FilmPreset(rawValue: photo.presetID) else {
            throw JournalError.invalidJob
        }
        let id = photo.id
        if FileManager.default.fileExists(atPath: directory(for: id).path) {
            return try job(for: id)
        }
        var saved = FetchDescriptor<Photo>(predicate: #Predicate { $0.id == id })
        saved.fetchLimit = 1
        guard try ModelContext(container).fetchCount(saved) == 0 else { return nil }

        let date = try photo.capturedAt ?? url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date()
        let source = FilmSource.preset(preset)
        let lut = try FilmProcessor.shared.loadLUT(source: source)
        let recipe = CaptureRecipe(id: id, captureDate: date, filterName: source.photoFilterName,
            displayLabel: nil, focalLength: 0, outputQuality: nil, profile: source.captureRenderProfile,
            grainSeed: .random(in: 0 ... .max), location: nil, lutDimension: lut.dimension,
            chromaticSceneCCT: nil, photoDisplayTime: nil, plan: .resolve(mode: .quality), preservesSourceFocalLength: true,
            curve: .preset(.none), lutIntensity: 1, filmResource: try PhotoFilmResources.retain(lut))
        return try stage(recipe: recipe, imageData: Data(contentsOf: url, options: .mappedIfSafe), movieURL: nil, lut: lut)
    }
}
