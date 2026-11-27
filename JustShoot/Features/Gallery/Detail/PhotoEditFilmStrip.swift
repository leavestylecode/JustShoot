import SwiftUI

struct PhotoEditFilmStrip: View {
    let films: [FilmSource]
    let hasCameraOriginal: Bool
    @Binding var recipe: PhotoEditRecipe

    private var selected: String {
        recipe.filmID ?? (recipe.useCameraOriginal ? "camera-original" : "as-shot")
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    base("as-shot", title: String(localized: "As Shot"), symbol: "photo")
                    if hasCameraOriginal {
                        base("camera-original", title: String(localized: "Camera original"), symbol: "camera")
                    }
                    ForEach(films) { film in
                        let title = if case .preset(let preset) = film { preset.tileTitle } else { film.displayName }
                        choice(film.id, title: title, label: film.displayName) {
                            FilmSourceCoverThumbnail(source: film)
                        } action: {
                            if recipe.filmID != film.id { recipe.intensity = 1 }
                            recipe.filmID = film.id
                            recipe.useCameraOriginal = hasCameraOriginal
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .scrollIndicators(.hidden)
            .task { reader.scrollTo(selected, anchor: .center) }
        }
        .frame(height: 76)
    }

    private func base(_ id: String, title: String, symbol: String) -> some View {
        choice(id, title: title, label: title) {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                .overlay { Image(systemName: symbol).font(.title3) }
        } action: {
            recipe.filmID = nil
            recipe.useCameraOriginal = id == "camera-original"
        }
    }

    private func choice(_ id: String, title: String, label: String, @ViewBuilder cover: () -> some View,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                cover().frame(width: 51, height: 51)
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(selected == id ? Color.primary : Color.clear, lineWidth: 2) }
                Text(verbatim: title).font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(width: 74)
        }
        .buttonStyle(.plain)
        .id(id)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected == id ? .isSelected : [])
    }
}
