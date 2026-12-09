import XCTest
@testable import JustShoot

@MainActor
final class FilmPageSettingsTests: XCTestCase {
    private func withDefaults(_ test: (UserDefaults) throws -> Void) throws {
        let name = "film-page-settings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try test(defaults)
    }

    private func custom(_ id: UUID = UUID(), name: String = "Custom") -> FilmSource {
        .custom(id: id, displayName: name, iso: 200, fileName: "\(id).jslut")
    }

    private func settingsShowingAllPresets(_ defaults: UserDefaults) -> FilmPageSettings {
        let settings = FilmPageSettings(defaults: defaults)
        settings.preferences.addedPresetIDs = Set(FilmPagePreferences.catalogPresets.map(\.id))
        return settings
    }

    func testFreshSettingsShowCuratedFilmsAndBothTextLines() throws {
        try withDefaults { defaults in
            let settings = FilmPageSettings(defaults: defaults)
            let sources = FilmPreset.allCases.map(FilmSource.preset) + [custom()]
            XCTAssertEqual(settings.preferences.tileStyle, FilmTileStyle())
            let visible = settings.preferences.ordered(sources).filter(settings.preferences.isVisible)
            let curated: [FilmPreset] = [.kodakPortra400, .fujiC200, .fujiRawACROS, .fujiPro400H,
                                         .fujiRawClassicChrome, .fujiRawClassicNeg, .kodakKodachrome64, .kodakTriX400,
                                         .fujiProvia100F, .kodakGold200, .kodakEktar100]
            XCTAssertEqual(visible, curated.map(FilmSource.preset) + [sources.last!])
            XCTAssertEqual(settings.preferences.cameraSources(sources, current: .preset(.fujiProvia100F)), visible)
        }
    }

    func testPreferencesAndMixedFilmOrderSurviveRelaunch() throws {
        try withDefaults { defaults in
            let settings = settingsShowingAllPresets(defaults)
            let sources: [FilmSource] = [.preset(.fujiC200), .preset(.ilfordHP5Plus400), custom()]
            settings.preferences.tileStyle.showsTitle = false
            settings.preferences.tileStyle.showsSubtitle = false
            settings.setVisible(.ilfordHP5Plus400, false)
            settings.move(from: [2], to: 0, in: sources)

            let restored = FilmPageSettings(defaults: defaults)
            XCTAssertEqual(restored.preferences, settings.preferences)
            XCTAssertEqual(restored.preferences.tileStyle, FilmTileStyle(showsTitle: false, showsSubtitle: false))
            XCTAssertEqual(restored.preferences.ordered(sources).map(\.id), [sources[2].id, sources[0].id, sources[1].id])
            XCTAssertEqual(restored.preferences.ordered(sources).filter(restored.preferences.isVisible), [sources[2], sources[0]])
        }
    }

    func testHidingAndRestoringOfficialFilmsPreservesOrderAndIndividualChoices() throws {
        try withDefaults { defaults in
            let settings = settingsShowingAllPresets(defaults)
            let sources: [FilmSource] = [.preset(.fujiC200), custom(), .preset(.ilfordHP5Plus400)]
            settings.move(from: [2], to: 0, in: sources)
            settings.setVisible(.fujiC200, false)
            XCTAssertEqual(settings.preferences.ordered(sources).filter(settings.preferences.isVisible), [sources[2], sources[1]])
            settings.setVisible(.ilfordHP5Plus400, false)
            XCTAssertEqual(settings.preferences.ordered(sources).filter(settings.preferences.isVisible), [sources[1]])
            settings.setVisible(.ilfordHP5Plus400, true)
            XCTAssertEqual(settings.preferences.ordered(sources).filter(settings.preferences.isVisible), [sources[2], sources[1]])
            settings.setVisible(.fujiC200, true)
            XCTAssertEqual(settings.preferences.ordered(sources), [sources[2], sources[0], sources[1]])
        }
    }

    func testStaleAndDuplicateIDsDoNotLoseNewFilmsOrTheirIdentity() {
        let existing = custom(), added = custom()
        var preferences = FilmPagePreferences()
        preferences.orderedFilmIDs = [existing.id, "removed-film", existing.id, FilmPreset.ilfordHP5Plus400.id]
        let sources: [FilmSource] = [.preset(.fujiC200), .preset(.ilfordHP5Plus400), existing, added]
        XCTAssertEqual(preferences.ordered(sources), [existing, sources[1], sources[0], added])
        let renamed = custom(UUID(uuidString: existing.id)!, name: "Renamed")
        XCTAssertEqual(preferences.ordered([sources[0], renamed]).first?.displayName, "Renamed")
    }

    func testMovingMultipleFilmsDownAndDeletingCustomFilmPreservesRemainingOrder() throws {
        try withDefaults { defaults in
            let settings = settingsShowingAllPresets(defaults)
            let id = UUID()
            let sources: [FilmSource] = [.preset(.fujiC200), custom(id), .preset(.ilfordHP5Plus400), custom()]
            settings.move(from: [0, 1], to: 4, in: sources)
            XCTAssertEqual(settings.preferences.ordered(sources), [sources[2], sources[3], sources[0], sources[1]])
            settings.removeCustomFilm(id: id)
            let remaining = sources.filter { $0.id != id.uuidString }
            let restored = FilmPageSettings(defaults: defaults)
            XCTAssertEqual(restored.preferences.ordered(remaining), [sources[2], sources[3], sources[0]])
            XCTAssertFalse(restored.preferences.orderedFilmIDs.contains(id.uuidString))
        }
    }

    func testOlderPayloadUsesDefaultsForNewFieldsAndInvalidDataDoesNotCrash() throws {
        let oldData = Data(#"{"showsTitle":false,"orderedFilmIDs":["fujiRawClassicChrome"]}"#.utf8)
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: oldData)
        XCTAssertFalse(preferences.tileStyle.showsTitle)
        XCTAssertTrue(preferences.tileStyle.showsSubtitle)
        XCTAssertEqual(preferences.tileStyle.size, .medium)
        XCTAssertTrue(preferences.tileStyle.roundedCorners)
        XCTAssertEqual(preferences.orderedFilmIDs.first, "fujiRawClassicChrome")
        XCTAssertEqual(preferences.addedPresetIDs.count, 7)
        try withDefaults { defaults in
            defaults.set(Data("invalid".utf8), forKey: FilmPageSettings.storageKey)
            XCTAssertEqual(FilmPageSettings(defaults: defaults).preferences, FilmPagePreferences())
        }
    }

    func testUnknownCoverSizePreservesSavedFilmListAndOtherDisplayOptions() throws {
        let data = Data(#"{"addedPresetIDs":[],"tileSize":"future","roundedCorners":false,"showsSubtitle":false}"#.utf8)
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: data)
        XCTAssertEqual(preferences.tileStyle.size, .medium)
        XCTAssertEqual(preferences.tileStyle.cornerRadius, 0)
        XCTAssertFalse(preferences.tileStyle.showsSubtitle)
        XCTAssertTrue(preferences.addedPresetIDs.isEmpty)
    }

    func testResetOrderPersistsDefaultOrderAndKeepsAppearanceAndHiddenFilms() throws {
        try withDefaults { defaults in
            let settings = settingsShowingAllPresets(defaults)
            let sources: [FilmSource] = [.preset(.fujiC200), .preset(.fujiRawClassicChrome), custom(), custom()]
            let style = FilmTileStyle(showsTitle: false, showsSubtitle: true, size: .large, roundedCorners: false)
            settings.preferences.tileStyle = style
            settings.setVisible(.fujiRawClassicChrome, false)
            settings.move(from: [2, 3], to: 0, in: sources)
            XCTAssertNotEqual(settings.preferences.ordered(sources), sources)

            settings.resetOrder()

            let restored = FilmPageSettings(defaults: defaults)
            XCTAssertEqual(restored.preferences.ordered(sources), sources)
            XCTAssertEqual(restored.preferences.tileStyle, style)
            XCTAssertEqual(restored.preferences.ordered(sources).filter(restored.preferences.isVisible),
                [sources[0], sources[2], sources[3]])
        }
    }

    func testRemovedOfficialFilmsSwitchDoesNotOverrideIndividualVisibility() throws {
        try withDefaults { defaults in
            let oldData = Data(#"{"showsOfficialFilms":false,"hiddenPresetIDs":["fujiRawClassicChrome"],"orderedFilmIDs":["fujiRawClassicChrome","fujiC200"]}"#.utf8)
            defaults.set(oldData, forKey: FilmPageSettings.storageKey)
            let settings = FilmPageSettings(defaults: defaults)
            let sources: [FilmSource] = [.preset(.fujiC200), .preset(.fujiRawClassicChrome)]
            XCTAssertEqual(settings.preferences.ordered(sources), [sources[1], sources[0]])
            XCTAssertEqual(settings.preferences.ordered(sources).filter(settings.preferences.isVisible), [sources[0]])
        }
    }

    func testAddingAFilmIsImmediateIdempotentAndSurvivesRelaunch() throws {
        try withDefaults { defaults in
            let settings = FilmPageSettings(defaults: defaults)
            let source = FilmSource.preset(.ilfordHP5Plus400)
            XCTAssertFalse(settings.preferences.isVisible(source))
            settings.setVisible(.ilfordHP5Plus400, true)
            settings.setVisible(.ilfordHP5Plus400, true)
            XCTAssertTrue(settings.preferences.isVisible(source))
            XCTAssertEqual(settings.preferences.addedPresetIDs.count, FilmPagePreferences.defaultPresets.count + 1)
            XCTAssertEqual(FilmPageSettings(defaults: defaults).preferences, settings.preferences)
            settings.setVisible(.ilfordHP5Plus400, false)
            XCTAssertFalse(FilmPageSettings(defaults: defaults).preferences.isVisible(source))
        }
    }

    func testEmptySelectionStaysEmptyAfterRelaunch() throws {
        try withDefaults { defaults in
            let settings = FilmPageSettings(defaults: defaults)
            settings.preferences.addedPresetIDs = []
            XCTAssertTrue(FilmPageSettings(defaults: defaults).preferences.addedPresetIDs.isEmpty)
        }
    }

    func testPreviousDefaultSelectionsUpgradeOnceAndAllowManualChanges() throws {
        let versions: [(Int?, [String])] = [
            (nil, ["kodakPortra400", "kodakGold200", "fujiPro400H", "fujiC200", "kodakEktar100",
                   "fujiRawVelvia", "ilfordHP5Plus400", "kodakTriX400", "fujiRawClassicChrome"]),
            (1, ["kodakPortra400", "fujiRawVelvia", "fujiRawACROS", "fujiPro400H",
                 "fujiRawClassicChrome", "fujiRawClassicNeg", "kodakKodachrome64", "kodakTriX400"]),
            (2, ["kodakPortra400", "fujiRawVelvia", "fujiRawACROS", "fujiPro400H",
                 "fujiRawClassicChrome", "fujiRawClassicNeg", "kodakKodachrome64", "kodakTriX400",
                 "fujiProvia100F", "kodakGold200", "kodakEktar100"])
        ]
        for (version, oldIDs) in versions {
            try withDefaults { defaults in
                var payload: [String: Any] = ["addedPresetIDs": oldIDs, "showsSubtitle": false]
                if let version { payload["selectionVersion"] = version }
                defaults.set(try JSONSerialization.data(withJSONObject: payload), forKey: FilmPageSettings.storageKey)
                let settings = FilmPageSettings(defaults: defaults)
                XCTAssertEqual(settings.preferences.addedPresetIDs, Set(FilmPagePreferences.defaultPresets.map(\.id)))
                XCTAssertTrue(settings.preferences.orderedFilmIDs.isEmpty)
                XCTAssertFalse(settings.preferences.tileStyle.showsSubtitle)

                settings.setVisible(.fujiC200, false)
                XCTAssertFalse(settings.preferences.isVisible(.preset(.fujiC200)))
                XCTAssertEqual(FilmPageSettings(defaults: defaults).preferences, settings.preferences)
            }
        }
    }

    func testVersionOneCustomSelectionKeepsItsMembershipAndImplicitOrder() throws {
        let saved = Data(#"{"selectionVersion":1,"addedPresetIDs":["kodakGold200","fujiRawClassicChrome","fujiRawASTIA"]}"#.utf8)
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: saved)
        let sources = FilmPreset.allCases.map(FilmSource.preset)
        let expected: [FilmSource] = [.preset(.fujiRawClassicChrome), .preset(.kodakGold200)]
        XCTAssertEqual(preferences.cameraSources(sources, current: .preset(.kodakGold200)), expected)
    }

    func testCustomSelectionKeepsPreviousImplicitOrderAfterAnImportedFilm() throws {
        let imported = custom()
        let selected: [FilmPreset] = [.fujiC200, .kodakEktar100, .kodakTriX400, .fujiRawClassicChrome]
        let hiddenImport = UUID().uuidString
        let payload = try JSONSerialization.data(withJSONObject: [
            "addedPresetIDs": selected.map(\.id), "orderedFilmIDs": [imported.id],
            "hiddenCustomLUTIDs": [hiddenImport]
        ])
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: payload)
        let sources = FilmPreset.allCases.map(FilmSource.preset) + [imported]
        XCTAssertEqual(preferences.ordered(sources).filter(preferences.isVisible),
                       [imported] + selected.map(FilmSource.preset))
        XCTAssertEqual(preferences.hiddenCustomLUTIDs, [hiddenImport])
        XCTAssertEqual(try JSONDecoder().decode(FilmPagePreferences.self, from: JSONEncoder().encode(preferences)), preferences)
    }

    func testSlideSelectionMigratesToOneLookPerFamilyAndKeepsMixedOrder() throws {
        try withDefaults { defaults in
            let imported = custom()
            let payload = try JSONSerialization.data(withJSONObject: [
                "addedPresetIDs": ["fujiVelvia50", "fujiProvia100F", "fujiSlideProvia100F"],
                "orderedFilmIDs": ["fujiSlideProvia100F", imported.id, "fujiVelvia50", "fujiProvia100F"]
            ])
            defaults.set(payload, forKey: FilmPageSettings.storageKey)
            let settings = FilmPageSettings(defaults: defaults)
            let sources = FilmPreset.allCases.map(FilmSource.preset) + [imported]
            let expected: [FilmSource] = [.preset(.fujiProvia100F), imported]
            XCTAssertEqual(settings.preferences.orderedFilmIDs, expected.map(\.id))
            XCTAssertEqual(settings.preferences.addedPresetIDs, ["fujiProvia100F"])
            XCTAssertEqual(settings.preferences.ordered(sources).filter(settings.preferences.isVisible), expected)
            XCTAssertEqual(settings.preferences.cameraSources(sources, current: .preset(.fujiVelvia50)), expected)
            XCTAssertEqual(FilmPageSettings(defaults: defaults).preferences, settings.preferences)
        }
    }

    func testOrderedButUnaddedVariantsStayUnaddedAfterMigration() throws {
        let payload = Data(#"{"addedPresetIDs":[],"orderedFilmIDs":["fujiVelvia50","fujiSlideProvia100F"]}"#.utf8)
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: payload)
        XCTAssertTrue(preferences.addedPresets.isEmpty)
        XCTAssertEqual(preferences.orderedFilmIDs, ["fujiProvia100F"])
    }

    func testHiddenVariantsDoNotMoveTheVisibleFilmAheadOfAnImport() throws {
        let imported = custom()
        let payload = try JSONSerialization.data(withJSONObject: [
            "addedPresetIDs": ["fujiRawVelvia", "fujiSlideProvia100F"],
            "orderedFilmIDs": ["fujiVelvia50", "fujiProvia100F", imported.id, "fujiSlideProvia100F", "fujiRawVelvia"]
        ])
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: payload)
        XCTAssertEqual(preferences.orderedFilmIDs, [imported.id, "fujiProvia100F"])
    }

    func testLegacySelectionAndOrderAreMigratedWithoutReseedingNineFilms() throws {
        try withDefaults { defaults in
            let payload = Data(#"{"hiddenPresetIDs":["fujiC200"],"orderedFilmIDs":["kodakPortra400","fujiRawASTIA"]}"#.utf8)
            defaults.set(payload, forKey: FilmPageSettings.storageKey)
            let settings = FilmPageSettings(defaults: defaults)
            XCTAssertEqual(settings.preferences.addedPresetIDs.count, 6)
            XCTAssertFalse(settings.preferences.isVisible(.preset(.fujiC200)))
            XCTAssertFalse(settings.preferences.isVisible(.preset(.kodakPortra800)))
            let ordered = settings.preferences.ordered(FilmPreset.allCases.map(FilmSource.preset))
            XCTAssertEqual(Array(ordered.prefix(2)), [.preset(.kodakPortra400), .preset(.fujiRawClassicChrome)])
            let data = try XCTUnwrap(defaults.data(forKey: FilmPageSettings.storageKey))
            let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNotNil(stored["addedPresetIDs"])
            XCTAssertNil(stored["hiddenPresetIDs"])
        }
    }

    func testLegacyEmptySelectionStaysEmptyAndPreservesImportedFilmOrder() throws {
        try withDefaults { defaults in
            let imported = custom()
            let legacyIDs = ["fujiRawVelvia", "fujiRawASTIA", "fujiRawClassicChrome", "fujiRawClassicNeg",
                "fujiRawACROS", "fujiC200", "fujiPro400H", "fujiProvia100F", "kodakPortra400"]
            let payload = try JSONSerialization.data(withJSONObject: [
                "hiddenPresetIDs": legacyIDs, "orderedFilmIDs": [imported.id, "fujiRawASTIA"]
            ])
            defaults.set(payload, forKey: FilmPageSettings.storageKey)
            let settings = FilmPageSettings(defaults: defaults)
            let sources = FilmPreset.allCases.map(FilmSource.preset) + [imported]
            XCTAssertTrue(settings.preferences.addedPresets.isEmpty)
            XCTAssertEqual(settings.preferences.ordered(sources).filter(settings.preferences.isVisible), [imported])
            XCTAssertEqual(FilmPageSettings(defaults: defaults).preferences, settings.preferences)
        }
    }

    func testLegacyDefaultOrderAndMembershipSurviveCatalogExpansion() throws {
        let payload = Data(#"{"hiddenPresetIDs":[],"orderedFilmIDs":[]}"#.utf8)
        let preferences = try JSONDecoder().decode(FilmPagePreferences.self, from: payload)
        let expected: [FilmPreset] = [.fujiRawClassicChrome, .fujiRawClassicNeg,
            .fujiRawACROS, .fujiC200, .fujiPro400H, .fujiProvia100F, .kodakPortra400]
        let visible = preferences.ordered(FilmPreset.allCases.map(FilmSource.preset)).filter(preferences.isVisible)
        XCTAssertEqual(visible, expected.map(FilmSource.preset))
        XCTAssertEqual(Set(preferences.addedPresets), Set(expected))
    }

    func testCameraUsesLibraryOrderAndIncludesAnUnaddedCurrentFilmOnce() {
        var preferences = FilmPagePreferences()
        let customFilm = custom()
        let current = FilmSource.preset(.ilfordHP5Plus400)
        let sources = FilmPreset.allCases.map(FilmSource.preset) + [customFilm]
        preferences.orderedFilmIDs = [customFilm.id, FilmPreset.fujiC200.rawValue]
        let visible = preferences.ordered(sources).filter(preferences.isVisible)
        XCTAssertEqual(preferences.cameraSources(sources, current: current), visible + [current])
        XCTAssertEqual(preferences.cameraSources(sources, current: customFilm), visible)
        XCTAssertFalse(preferences.addedPresetIDs.contains(FilmPreset.ilfordHP5Plus400.rawValue))
    }

    func testRetiredSelectionsAreRemovedFromSavedOrderAndCannotBeAddedAgain() throws {
        let retired: [FilmPreset] = [.fujiRawVelvia, .fujiVelvia50, .fujiRawASTIA,
                                     .fujiSuperiaXTRA400, .kodakPortra800, .kodakTMax100]
        let imported = custom()
        let payload = try JSONSerialization.data(withJSONObject: [
            "selectionVersion": 2,
            "addedPresetIDs": retired.map(\.id) + [FilmPreset.fujiC200.id],
            "orderedFilmIDs": [imported.id] + retired.map(\.id) + [FilmPreset.fujiC200.id]
        ])
        try withDefaults { defaults in
            defaults.set(payload, forKey: FilmPageSettings.storageKey)
            let settings = FilmPageSettings(defaults: defaults)
            let sources = FilmPreset.allCases.map(FilmSource.preset) + [imported]
            for preset in retired {
                settings.setVisible(preset, true)
                XCTAssertEqual(settings.preferences.cameraSources(sources, current: .preset(preset)), [imported, .preset(.fujiC200)])
                XCTAssertFalse(settings.preferences.isVisible(.preset(preset)))
            }
            XCTAssertEqual(settings.preferences.orderedFilmIDs, [imported.id, FilmPreset.fujiC200.id])
            XCTAssertEqual(settings.preferences.addedPresetIDs, [FilmPreset.fujiC200.id])
        }
    }
}
