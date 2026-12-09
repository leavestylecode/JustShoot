import XCTest
@testable import JustShoot

@MainActor
final class GalleryPhotoFilterTests: XCTestCase {
    private func photo(_ assetID: String?, _ film: String?, label: String? = nil) -> Photo {
        let photo = Photo(assetLocalIdentifier: assetID, imageData: nil, filmPresetName: film)
        photo.filmDisplayLabel = label
        return photo
    }

    func testSwitchingFromFavoritesToFilmReplacesTheScopeForGridPagerAndSelection() {
        let gold = FilmPreset.kodakGold200
        let first = photo("a", gold.id)
        let other = photo("b", FilmPreset.fujiC200.id)
        let last = photo("c", gold.id)
        let ordinary = photo("d", gold.id)
        let legacy = photo(nil, gold.id)
        let rows = [first, other, last, ordinary, legacy]
        let favorites = GalleryFavorites.loaded(["a", "b", "c", "outside-the-album"])
        var selection = GalleryPhotoFilter.favorites
        let hearts = GalleryFilterResults(rows, filter: selection, favorites: favorites)
        XCTAssertEqual(hearts.catalog.ids, [first.id, other.id, last.id])
        XCTAssertEqual(hearts.favoriteCandidates, ["a", "b", "c", "d"])

        selection = .film(.preset(gold))
        let film = GalleryFilterResults(rows, filter: selection, favorites: favorites)
        XCTAssertEqual(film.catalog.ids, [first.id, last.id, ordinary.id, legacy.id])
        XCTAssertEqual(film.catalog.items.map(\.id), film.catalog.ids)
        XCTAssertEqual(film.catalog.photos.map(\.id), film.catalog.ids)
        XCTAssertEqual(film.catalog.indexByID[last.id], 1)
        XCTAssertNil(film.catalog[other.id])
        XCTAssertTrue(film.favoriteCandidates.isEmpty)
        XCTAssertEqual(film.films.map(\.title), ["Fuji C200", "Kodak Gold 200"])

        let cleared = GalleryFilterResults(rows, filter: .all, favorites: .accessDenied)
        XCTAssertEqual(cleared.catalog.ids, rows.map(\.id))
    }

    func testCustomLUTIdentitySurvivesRenameLegacyIDAndDuplicateDisplayNames() {
        let id = UUID(), otherID = UUID()
        let old = photo("a", id.uuidString.lowercased(), label: "First name")
        let renamed = photo("b", "custom:\(id.uuidString)", label: "Summer")
        let different = photo("c", "custom:\(otherID.uuidString)", label: "Summer")
        let result = GalleryFilterResults([old, renamed, different], filter: .film(.custom(id)), favorites: .loading)
        XCTAssertEqual(result.catalog.ids, [old.id, renamed.id])
        XCTAssertEqual(Set(result.films.map(\.id)), [.custom(id), .custom(otherID)])
        XCTAssertEqual(Set(result.films.map(\.title)).count, 2)
        XCTAssertTrue(result.films.allSatisfy { $0.title.hasPrefix("Summer") })
    }

    func testMissingMetadataAndUnmatchedFavoritesKeepFilterChoicesAvailable() {
        let unknown = photo("a", nil)
        let labelOnly = photo(nil, nil, label: "Old film")
        let recorded = photo("c", "discontinued", label: "Old film")
        let rows = [unknown, labelOnly, recorded]
        let result = GalleryFilterResults(rows, filter: .all, favorites: .loading)
        XCTAssertEqual(result.catalog.ids, rows.map(\.id))
        XCTAssertEqual(Set(result.films.map(\.id)), [.label("Old film"), .recorded("discontinued")])
        let empty = GalleryFilterResults(rows, filter: .favorites, favorites: .loaded([]))
        XCTAssertTrue(empty.catalog.ids.isEmpty)
        XCTAssertEqual(empty.films.map(\.id), result.films.map(\.id))
        XCTAssertTrue(GalleryFilterResults([unknown], filter: .all, favorites: .loading).films.isEmpty)
    }

    func testSparseFilterStartsAtBrowsingSizeWhileFullOverviewKeepsItsDensity() {
        XCTAssertEqual(SquareGridLayout.initialFilteredColumns(preferred: 15, defaultColumns: 3, count: 2), 3)
        XCTAssertEqual(SquareGridLayout.initialFilteredColumns(preferred: 30, defaultColumns: 3, count: 600), 30)
        XCTAssertEqual(SquareGridLayout.initialFilteredColumns(preferred: 1, defaultColumns: 3, count: 2), 1)
    }
}
