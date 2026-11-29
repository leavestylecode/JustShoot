import SwiftUI

struct PhotoEditFilmStrip: View {
    let films: [FilmSource]
    let hasCameraOriginal: Bool
    let retainedFilm: (id: String, name: String, recipe: PhotoEditRecipe)?
    @Binding var recipe: PhotoEditRecipe

    private var selected: String {
        recipe.filmID ?? (recipe.useCameraOriginal ? "camera-original" : "as-shot")
    }

    var body: some View {
        PhotoEditPresetStrip(selectedID: selected) { width in
            base("as-shot", title: String(localized: "As Shot"), symbol: "photo", width: width)
            if hasCameraOriginal {
                base("camera-original", title: String(localized: "Camera original"), symbol: "camera", width: width)
            }
            if let retainedFilm {
                PhotoEditPresetButton(title: retainedFilm.name, width: width, selected: selected == retainedFilm.id) {
                    recipe.filmID = retainedFilm.id
                    recipe.intensity = retainedFilm.recipe.intensity
                    recipe.useCameraOriginal = retainedFilm.recipe.useCameraOriginal
                } preview: {
                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                        .overlay { Image(systemName: "camera.filters").font(.title3) }
                }
                .id(retainedFilm.id)
            }
            ForEach(films) { film in
                let title = if case .preset(let preset) = film { preset.tileTitle } else { film.displayName }
                PhotoEditPresetButton(title: title, width: width, selected: selected == film.id) {
                    if recipe.filmID != film.id { recipe.intensity = 1 }
                    recipe.filmID = film.id
                    recipe.useCameraOriginal = hasCameraOriginal
                } preview: {
                    FilmSourceCoverThumbnail(source: film)
                }
                .id(film.id)
                .accessibilityLabel(film.displayName)
            }
        }
    }

    private func base(_ id: String, title: String, symbol: String, width: CGFloat) -> some View {
        PhotoEditPresetButton(title: title, width: width, selected: selected == id) {
            recipe.filmID = nil
            recipe.useCameraOriginal = id == "camera-original"
        } preview: {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                .overlay { Image(systemName: symbol).font(.title3) }
        }
        .id(id)
    }
}
