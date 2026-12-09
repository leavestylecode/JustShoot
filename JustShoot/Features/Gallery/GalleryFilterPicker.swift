import SwiftUI

struct GalleryFilterPicker: View {
    let selection: GalleryPhotoFilter
    let films: [GalleryFilterResults.FilmOption]
    let onSelect: (GalleryPhotoFilter) -> Void

    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 50
    @ScaledMetric(relativeTo: .caption) private var headingHeight: CGFloat = 32

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                row(.all, title: Text("All Photos")) {
                    Image(systemName: "photo.on.rectangle")
                }
                row(.favorites, title: Text("Favorites")) {
                    Image(systemName: "heart")
                }
                if !films.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Divider()
                        Text("Films")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 12)
                            .frame(maxHeight: .infinity, alignment: .bottomLeading)
                            .accessibilityAddTraits(.isHeader)
                    }
                    .frame(height: headingHeight)
                    ForEach(films) { film in
                        row(.film(film.id), title: Text(verbatim: film.title)) {
                            cover(for: film.id)
                        }
                    }
                }
            }
            .padding(8)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(idealWidth: 292, idealHeight: min(440,
            16 + CGFloat(2 + films.count) * rowHeight + (films.isEmpty ? 0 : headingHeight)))
        .accessibilityIdentifier("gallery.filter.options")
    }

    private func row(_ filter: GalleryPhotoFilter, title: Text, @ViewBuilder icon: () -> some View) -> some View {
        Button { onSelect(filter) } label: {
            HStack(spacing: 12) {
                icon()
                    .frame(width: 34, height: 34)
                    .accessibilityHidden(true)
                title
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selection == filter {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == filter ? .isSelected : [])
    }

    @ViewBuilder private func cover(for key: GalleryFilmKey) -> some View {
        if case let .preset(preset) = key, let filename = preset.libraryCardImage {
            VaultImage(filename: filename, maxPixel: Int(34 * displayScale), placeholderSystemImage: "film")
                .clipShape(.rect(cornerRadius: 5))
        } else {
            CustomLUTCover()
                .clipShape(.rect(cornerRadius: 5))
        }
    }
}
