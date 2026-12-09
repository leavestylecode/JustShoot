import XCTest
@testable import JustShoot

final class FilmLUTCatalogTests: XCTestCase {
    func testCatalogHasTwelveSelectableLooksWithAvailableCovers() throws {
        let catalog = try XCTUnwrap(FilmLUTCatalog.availablePresets())
        XCTAssertEqual(catalog.count, 12)
        XCTAssertEqual(Set(catalog), Set(FilmPreset.allCases).subtracting([
            .fujiRawASTIA, .fujiSuperiaXTRA400, .kodakPortra800, .kodakTMax100,
            .fujiRawVelvia, .fujiVelvia50, .fujiSlideProvia100F
        ]))
        XCTAssertEqual(catalog.prefix(FilmPagePreferences.defaultPresets.count), FilmPagePreferences.defaultPresets[...])
        for preset in catalog {
            let filename = try XCTUnwrap(preset.libraryCardImage)
            XCTAssertNotNil(Bundle.main.url(forResource: filename, withExtension: nil), filename)
        }
    }

    func testPackagingAndMissingLUTsNeverBecomeSelectableFilms() {
        let looks = FilmLUTCatalog.presets(withLUTs: ["00001_000", "KodakPortra400", "FujiC200"])
        XCTAssertEqual(looks, [.kodakPortra400, .fujiC200])
        XCTAssertTrue(FilmLUTCatalog.presets(withLUTs: []).isEmpty)
    }

    func testOnlyCurrentProviaAppearsAmongLegacySlideTables() {
        let films = FilmLUTCatalog.presets(withLUTs: ["FujiRawVelvia", "FujiVelvia50", "FujiRawPROVIA", "FujiProvia100F"])
        XCTAssertEqual(films, [.fujiProvia100F])
        XCTAssertTrue(FilmLUTCatalog.presets(withLUTs: ["FujiVelvia50", "FujiProvia100F"]).isEmpty)
    }
}
