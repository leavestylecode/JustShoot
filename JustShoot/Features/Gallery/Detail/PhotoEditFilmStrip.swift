import SwiftUI

struct PhotoEditFilmStrip: View {
    struct PhotoFilm {
        let id: String
        let name: String
        let source: FilmSource?

        init?(saved: PhotoEditRecipe, name: String?, catalog: [FilmSource], visible: [FilmSource]) {
            guard let id = saved.filmID, !visible.contains(where: { $0.id == id }) else { return nil }
            self.id = id
            source = catalog.first { $0.id == id } ?? FilmPreset(rawValue: id).map(FilmSource.preset)
            self.name = name ?? source?.displayName ?? String(localized: "Custom LUT")
        }
    }

    enum BaseOption: Identifiable, Equatable {
        case asShot
        case cameraOriginal

        static func available(hasCameraOriginal: Bool, hasCaptureRecipe: Bool) -> [Self] {
            hasCameraOriginal && !hasCaptureRecipe ? [.asShot, .cameraOriginal] : []
        }

        private var useCameraOriginal: Bool { self == .cameraOriginal }

        var id: String { useCameraOriginal ? "camera-original" : "as-shot" }

        var title: LocalizedStringResource {
            switch self {
            case .asShot: "As Shot"
            case .cameraOriginal: "Camera original"
            }
        }

        var symbol: String {
            switch self {
            case .asShot: "photo"
            case .cameraOriginal: "camera"
            }
        }

        var hint: LocalizedStringResource {
            switch self {
            case .asShot: "Uses the photo’s captured look as the starting image."
            case .cameraOriginal: "Uses the camera image before the capture look was applied."
            }
        }

        func isSelected(in recipe: PhotoEditRecipe) -> Bool {
            recipe.filmID == nil && recipe.useCameraOriginal == useCameraOriginal
        }

        func apply(to recipe: inout PhotoEditRecipe) {
            recipe.filmID = nil
            recipe.useCameraOriginal = useCameraOriginal
        }
    }

    let films: [FilmSource]
    let hasCameraOriginal: Bool
    let asShot: PhotoEditRecipe?
    let saved: PhotoEditRecipe
    let photoFilm: PhotoFilm?
    let unavailableFilm: Bool
    @Binding var recipe: PhotoEditRecipe

    var body: some View {
        let bases = BaseOption.available(hasCameraOriginal: hasCameraOriginal, hasCaptureRecipe: asShot != nil)
        let selected = recipe.filmID ?? bases.first { $0.isSelected(in: recipe) }?.id
        return VStack(spacing: 4) {
            if unavailableFilm {
                Label("The recorded film is unavailable on this device.", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            PhotoEditPresetStrip(selectedID: selected) { width in
                if let photoFilm {
                    PhotoEditPresetButton(title: photoFilm.name, width: width, selected: selected == photoFilm.id,
                                          caption: "Used in photo") {
                        choose(photoFilm.id)
                    } preview: {
                        if let source = photoFilm.source { FilmSourceCoverThumbnail(source: source) }
                        else { CustomLUTCover().clipShape(.rect(cornerRadius: 8)) }
                    }
                    .id(photoFilm.id)
                }
                ForEach(bases) { option in
                    PhotoEditPresetButton(title: String(localized: option.title), width: width, selected: option.isSelected(in: recipe),
                                          caption: option.isSelected(in: saved) ? "Used in photo" : nil) {
                        option.apply(to: &recipe)
                    } preview: {
                        RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                            .overlay { Image(systemName: option.symbol).font(.title3) }
                    }
                    .accessibilityHint(Text(option.hint))
                    .id(option.id)
                }
                ForEach(films) { film in
                    let title = if case .preset(let preset) = film { preset.tileTitle } else { film.displayName }
                    PhotoEditPresetButton(title: title, width: width, selected: selected == film.id,
                                          caption: saved.filmID == film.id ? "Used in photo" : nil) {
                        choose(film.id)
                    } preview: { FilmSourceCoverThumbnail(source: film) }
                    .id(film.id)
                    .accessibilityLabel(film.displayName)
                }
            }
            .overlay {
                if films.isEmpty && photoFilm == nil && bases.isEmpty {
                    Text("No films shown").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func choose(_ id: String) {
        recipe.selectFilm(id, saved: saved, capture: asShot, hasCameraOriginal: hasCameraOriginal)
    }
}
