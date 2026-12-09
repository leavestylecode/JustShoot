import SwiftData
import SwiftUI
import UIKit
import XCTest
@testable import JustShoot

final class FilmCardLibraryViewTests: XCTestCase {
    func testSectionsUnifyOfficialAndCustomByVisibilityAndUserOrder() {
        var preferences = FilmPagePreferences()
        preferences.addedPresetIDs = [
            FilmPreset.kodakTriX400.rawValue,
            FilmPreset.fujiC200.rawValue
        ]
        let visibleLUT = HomeCustomFilter(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            displayName: "Warm Cine",
            iso: 400,
            fileName: "warm.v8.jslut",
            dimension: 33
        )
        let hiddenLUT = HomeCustomFilter(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            displayName: "Teal Night",
            iso: 800,
            fileName: "teal.v8.jslut",
            dimension: 65
        )
        preferences.hiddenCustomLUTIDs = [hiddenLUT.id.uuidString]
        preferences.orderedFilmIDs = [
            FilmPreset.fujiC200.rawValue,
            visibleLUT.id.uuidString,
            FilmPreset.kodakTriX400.rawValue
        ]

        let presets: [FilmPreset] = [.kodakPortra400, .kodakTriX400, .fujiC200, .fujiRawACROS]
        let sections = FilmCardLibraryView.sections(
            presets: presets,
            customLUTs: [visibleLUT, hiddenLUT],
            preferences: preferences
        )

        XCTAssertEqual(
            sections.shown,
            [.official(.fujiC200), .custom(visibleLUT), .official(.kodakTriX400)]
        )
        XCTAssertEqual(
            sections.hidden,
            [.custom(hiddenLUT), .official(.kodakPortra400), .official(.fujiRawACROS)]
        )
        XCTAssertEqual(sections.totalCount, 6)
        XCTAssertFalse(VaultFilmItem.official(.fujiC200).isCustom)
        XCTAssertTrue(VaultFilmItem.custom(visibleLUT).isCustom)
    }

    func testColumnCountUsesThreeOnCompactPhonesAndExpandsOnRegularDisplays() {
        XCTAssertEqual(FilmCardLibraryView.columnCount(for: 375, isRegular: false), 3)
        XCTAssertEqual(FilmCardLibraryView.columnCount(for: 393, isRegular: false), 3)
        XCTAssertEqual(FilmCardLibraryView.columnCount(for: 834, isRegular: true), 5)
        XCTAssertEqual(FilmCardLibraryView.columnCount(for: 1194, isRegular: true), 6)
    }

    @MainActor
    func testCustomLUTVisibilityPersistsAndClearsOnRemoval() throws {
        let suite = "film-card-library-custom-vis-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let id = UUID()
        let source = FilmSource.custom(id: id, displayName: "Tokyo Dusk", iso: 400, fileName: "\(id).v8.jslut")
        let settings = FilmPageSettings(defaults: defaults)
        XCTAssertTrue(settings.preferences.isVisible(source))

        settings.setCustomVisible(id, false)
        XCTAssertFalse(settings.preferences.isVisible(source))
        XCTAssertFalse(FilmPageSettings(defaults: defaults).preferences.isVisible(source))

        settings.setCustomVisible(id, true)
        XCTAssertTrue(settings.preferences.isVisible(source))

        settings.setCustomVisible(id, false)
        settings.removeCustomFilm(id: id)
        XCTAssertTrue(FilmPageSettings(defaults: defaults).preferences.hiddenCustomLUTIDs.isEmpty)
    }

    @MainActor
    func testLibraryAndDetailViewsRenderAcrossAppearances() async throws {
        let suite = "film-card-library-render-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = FilmPageSettings(defaults: defaults)
        let library = FilmCardLibrary { FilmPagePreferences.catalogPresets }
        await library.loadIfNeeded()
        XCTAssertEqual(library.presets.count, 12)

        for preset in library.presets {
            if let filename = preset.libraryCardImage {
                _ = await FilmCardImageCache.shared.loadImage(imageName: filename, maxPixel: 384)
            }
        }
        if let goldCover = FilmPreset.kodakGold200.libraryCardImage {
            _ = await FilmCardImageCache.shared.loadImage(imageName: goldCover, maxPixel: 1024)
        }
        if let firstScene = FilmPreset.kodakGold200.recommendations.first?.scene.filename {
            _ = await FilmCardImageCache.shared.loadImage(imageName: firstScene, maxPixel: 1024, gradedWith: .kodakGold200)
        }
        if let portraCover = FilmPreset.kodakPortra400.libraryCardImage {
            _ = await FilmCardImageCache.shared.loadImage(imageName: portraCover, maxPixel: 1024)
        }
        if let portraScene = FilmPreset.kodakPortra400.recommendations.first?.scene.filename {
            _ = await FilmCardImageCache.shared.loadImage(imageName: portraScene, maxPixel: 1024, gradedWith: .kodakPortra400)
        }

        let warmCine = HomeCustomFilter(
            id: UUID(uuidString: "0A111111-2222-3333-4444-555555555551")!,
            displayName: "Warm Cine",
            iso: 400,
            fileName: "warm.v8.jslut",
            dimension: 33
        )
        let tokyoNight = HomeCustomFilter(
            id: UUID(uuidString: "0B111111-2222-3333-4444-555555555552")!,
            displayName: "Tokyo Night",
            iso: 800,
            fileName: "tokyo.v8.jslut",
            dimension: 65
        )
        let sampleCustom = [warmCine, tokyoNight]

        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        let container = try ModelContainer(
            for: CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )

        let std = UserDefaults.standard
        let oldEnabled = std.object(forKey: "appearance.background.enabled")
        let oldStyle = std.object(forKey: "appearance.background.style")
        let oldPalette = std.object(forKey: "appearance.background.palette")
        defer {
            if let oldEnabled { std.set(oldEnabled, forKey: "appearance.background.enabled") } else { std.removeObject(forKey: "appearance.background.enabled") }
            if let oldStyle { std.set(oldStyle, forKey: "appearance.background.style") } else { std.removeObject(forKey: "appearance.background.style") }
            if let oldPalette { std.set(oldPalette, forKey: "appearance.background.palette") } else { std.removeObject(forKey: "appearance.background.palette") }
        }

        let baseSafe = root.view.safeAreaInsets

        func capture<V: View>(
            name: String,
            size: CGSize = CGSize(width: 393, height: 852),
            scheme: ColorScheme,
            locale: String = "zh-Hans",
            gradient: Bool = false,
            scrollToBottom: Bool = false,
            @ViewBuilder content: () -> V
        ) async throws {
            std.set(gradient, forKey: "appearance.background.enabled")
            std.set(BackgroundStyle.gradient.rawValue, forKey: "appearance.background.style")
            std.set(BackgroundPalette.cosmic.rawValue, forKey: "appearance.background.palette")

            window.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            let view = NavigationStack { content() }
                .modelContainer(container)
                .environment(\.horizontalSizeClass, .compact)
                .environment(\.locale, Locale(identifier: locale))
                .preferredColorScheme(scheme)
                .appVisualDesign()

            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
            host.additionalSafeAreaInsets = UIEdgeInsets(
                top: 0,
                left: -baseSafe.left,
                bottom: -baseSafe.bottom,
                right: -baseSafe.right
            )
            root.addChild(host)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(160))
            if scrollToBottom, let scroll = firstScrollView(in: host.view) {
                let maxY = max(-scroll.adjustedContentInset.top,
                               scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                scroll.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
                try await Task.sleep(for: .milliseconds(80))
            }
            host.view.layoutIfNeeded()

            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            XCTAssertNotNil(image.pngData())
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)

            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }

        // Mixed official + custom LUTs unified inside Shown & Hidden
        let exampleStocks: [FilmPreset] = [.kodakPortra400, .kodakGold200, .fujiPro400H, .fujiC200, .kodakEktar100]
        settings.preferences.addedPresetIDs = Set(exampleStocks.map(\.id))
        settings.preferences.hiddenCustomLUTIDs = [tokyoNight.id.uuidString]
        settings.preferences.orderedFilmIDs = [
            FilmPreset.kodakPortra400.rawValue,
            FilmPreset.kodakGold200.rawValue,
            warmCine.id.uuidString,
            FilmPreset.fujiPro400H.rawValue,
            FilmPreset.fujiC200.rawValue,
            FilmPreset.kodakEktar100.rawValue
        ]

        try await capture(name: "stocks-v2-light", scheme: .light) {
            FilmCardLibraryView(settings: settings, library: library, customLUTs: sampleCustom, onImportLUT: {})
        }
        try await capture(name: "stocks-v2-dark", scheme: .dark) {
            FilmCardLibraryView(settings: settings, library: library, customLUTs: sampleCustom, onImportLUT: {})
        }
        try await capture(name: "stocks-v2-cosmic", scheme: .dark, gradient: true) {
            FilmCardLibraryView(settings: settings, library: library, customLUTs: sampleCustom, onImportLUT: {})
        }

        // Fresh library with the curated defaults and no custom LUTs.
        settings.preferences = FilmPagePreferences()
        try await capture(name: "stocks-v2-default", scheme: .dark) {
            FilmCardLibraryView(settings: settings, library: library, customLUTs: [])
        }

        // Detail pages: toolbar visibility actions (+ / eye.slash) + single Start Shooting button
        try await capture(name: "detail-official-gold", scheme: .light, scrollToBottom: true) {
            FilmCardDetailView(preset: .kodakGold200, settings: settings)
        }
        settings.setVisible(.kodakPortra400, false)
        try await capture(name: "detail-official-portra", scheme: .dark) {
            FilmCardDetailView(preset: .kodakPortra400, settings: settings)
        }
        try await capture(name: "detail-custom-lut", scheme: .dark) {
            CustomLUTDetailView(lut: warmCine, settings: settings, onDelete: { _ in })
        }
        settings.setCustomVisible(tokyoNight.id, false)
        try await capture(name: "detail-custom-lut-hidden", scheme: .dark) {
            CustomLUTDetailView(lut: tokyoNight, settings: settings, onDelete: { _ in })
        }
    }

    @MainActor
    private func firstScrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for subview in view.subviews {
            if let found = firstScrollView(in: subview) { return found }
        }
        return nil
    }
}
