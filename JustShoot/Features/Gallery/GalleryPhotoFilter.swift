import Foundation

enum GalleryPhotoFilter: Hashable {
    case all
    case favorites
    case film(GalleryFilmKey)

    var symbol: String {
        switch self {
        case .all: "line.3.horizontal.decrease"
        case .favorites: "heart.fill"
        case .film: "film.fill"
        }
    }
}

enum GalleryFilmKey: Hashable {
    case preset(FilmPreset)
    case custom(UUID)
    case recorded(String)
    case label(String)

    init?(_ photo: Photo) {
        if let preset = photo.filmPreset {
            self = .preset(preset)
        } else if let id = photo.filmPresetName, !id.isEmpty {
            let look = PhotoFilmLook(filmID: id, filmName: nil, curve: nil)
            self = look.customID.map(Self.custom) ?? .recorded(id)
        } else if let label = photo.filmDisplayLabel, !label.isEmpty {
            self = .label(label)
        } else {
            return nil
        }
    }

    func title(label: String?) -> String {
        switch self {
        case .preset(let preset): preset.displayName
        case .custom: label ?? String(localized: "Custom LUT")
        case .recorded(let id): label ?? id
        case .label(let name): name
        }
    }

    var distinction: String? {
        switch self {
        case .custom(let id): String(id.uuidString.prefix(8))
        case .preset(let preset) where preset.rawSimulation != nil: "RAW"
        case .recorded(let id): id
        default: nil
        }
    }
}

enum GalleryFavorites: Equatable {
    case loading
    case loaded(Set<String>)
    case accessDenied

    func contains(_ id: String?) -> Bool {
        guard let id, case let .loaded(ids) = self else { return false }
        return ids.contains(id)
    }
}

/// Build at the query boundary so grid gestures and multi-selection reuse the same snapshot.
@MainActor
struct GalleryFilterResults {
    struct FilmOption: Identifiable {
        let id: GalleryFilmKey
        let title: String
    }

    let catalog: PhotoGalleryCatalog
    let films: [FilmOption]
    let favoriteCandidates: [String]

    func title(for filter: GalleryPhotoFilter) -> String {
        switch filter {
        case .all: String(localized: "All Photos")
        case .favorites: String(localized: "Favorites")
        case .film(let key): films.first(where: { $0.id == key })?.title ?? key.title(label: nil)
        }
    }

    init(_ photos: [Photo], filter: GalleryPhotoFilter, favorites: GalleryFavorites) {
        var keys = Set<GalleryFilmKey>()
        var labels: [GalleryFilmKey: String] = [:]
        var candidates: [String] = []
        var matches: [Photo] = []
        for photo in photos where !photo.isDeleted {
            let key = GalleryFilmKey(photo)
            if let key {
                keys.insert(key)
                if let label = photo.filmDisplayLabel, !label.isEmpty { labels[key] = label }
            }
            switch filter {
            case .all:
                break
            case .favorites:
                if let id = photo.assetLocalIdentifier {
                    candidates.append(id)
                    if favorites.contains(id) { matches.append(photo) }
                }
            case .film(let selected):
                if key == selected { matches.append(photo) }
            }
        }
        let options = keys.map { FilmOption(id: $0, title: $0.title(label: labels[$0])) }
        let byTitle = Dictionary(grouping: options, by: \.title)
        films = options.map { option in
            guard byTitle[option.title, default: []].count > 1, let suffix = option.id.distinction else { return option }
            return FilmOption(id: option.id, title: "\(option.title) · \(suffix)")
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        catalog = PhotoGalleryCatalog(filter == .all ? photos : matches)
        favoriteCandidates = candidates
    }
}
