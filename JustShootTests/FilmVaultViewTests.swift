import SwiftUI
import UIKit
import XCTest
@testable import JustShoot

final class FilmVaultViewTests: XCTestCase {
    func testFallbackPresetsAreActiveCatalogStocksWithCovers() {
        let catalog = Set(FilmPagePreferences.catalogPresets)
        XCTAssertEqual(FilmVaultView.fallbackPresets.count, 3)
        XCTAssertEqual(Set(FilmVaultView.fallbackPresets).count, 3)
        for preset in FilmVaultView.fallbackPresets {
            XCTAssertTrue(catalog.contains(preset), "\(preset.id) should belong to the active catalog")
            XCTAssertNotNil(preset.libraryCardImage, "\(preset.id) should provide a bundled cover image")
        }
    }

    func testShowcasedPresetsFollowDefaultHomeOrderWithFirstInCenter() {
        let preferences = FilmPagePreferences()
        let expected = Array(FilmPagePreferences.defaultPresets.prefix(3))
        let trio = FilmVaultView.showcasedPresets(for: preferences)
        XCTAssertEqual(trio, .init(leading: expected[1], center: expected[0], trailing: expected[2]))
    }

    func testShowcasedPresetsTrackCustomOrderAndBackfillWhenUnderThree() {
        var preferences = FilmPagePreferences()
        preferences.addedPresetIDs = [
            FilmPreset.fujiC200.rawValue,
            FilmPreset.kodakTriX400.rawValue,
            FilmPreset.fujiRawClassicNeg.rawValue,
            FilmPreset.kodakEktar100.rawValue
        ]
        preferences.orderedFilmIDs = [
            "custom-\(UUID().uuidString)",
            FilmPreset.kodakTriX400.rawValue,
            FilmPreset.fujiC200.rawValue,
            FilmPreset.fujiRawClassicNeg.rawValue
        ]
        XCTAssertEqual(
            FilmVaultView.showcasedPresets(for: preferences),
            .init(leading: .fujiC200, center: .kodakTriX400, trailing: .fujiRawClassicNeg)
        )

        // Fewer than three visible stocks backfills without duplicates, keeping the user's #1 in center.
        preferences.addedPresetIDs = [FilmPreset.fujiRawVelvia.rawValue]
        let single = FilmVaultView.showcasedPresets(for: preferences)
        XCTAssertEqual(single.center, .fujiRawVelvia)
        XCTAssertEqual(Set([single.leading, single.center, single.trailing]).count, 3)

        // Empty selection falls back to the three curated defaults with fallback[0] centered.
        preferences.addedPresetIDs = []
        let empty = FilmVaultView.showcasedPresets(for: preferences)
        XCTAssertEqual(
            empty,
            .init(
                leading: FilmVaultView.fallbackPresets[1],
                center: FilmVaultView.fallbackPresets[0],
                trailing: FilmVaultView.fallbackPresets[2]
            )
        )
    }

    func testColumnCountStacksOnCompactAndPairsOnWideDisplays() {
        XCTAssertEqual(FilmVaultView.columnCount(for: 393, isRegular: false), 1)
        XCTAssertEqual(FilmVaultView.columnCount(for: 466, isRegular: false), 1)
        XCTAssertEqual(FilmVaultView.columnCount(for: 744, isRegular: true), 2)
        XCTAssertEqual(FilmVaultView.columnCount(for: 834, isRegular: true), 2)
        XCTAssertEqual(FilmVaultView.columnCount(for: 1194, isRegular: true), 2)
    }

    @MainActor
    func testShowcaseCardsRenderAcrossAppearancesAndWidths() async throws {
        let suite = "film-vault-view-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let filmSettings = FilmPageSettings(defaults: defaults)
        let curveLibrary = FilmCurveLibrary(defaults: defaults)
        XCTAssertTrue(curveLibrary.add(CustomFilmCurve(name: "Warm S")))

        let trio = FilmVaultView.showcasedPresets(for: filmSettings.preferences)
        for preset in [trio.leading, trio.center, trio.trailing] {
            let filename = try XCTUnwrap(preset.libraryCardImage)
            let image = await FilmCardImageCache.shared.loadImage(imageName: filename, maxPixel: 384)
            XCTAssertNotNil(image, "Missing bundled cover \(filename)")
        }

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

        let baseSafe = root.view.safeAreaInsets
        let cases: [(name: String, size: CGSize, regular: Bool, scheme: ColorScheme, locale: String, gradient: Bool)] = [
            ("vault-final-light", CGSize(width: 393, height: 852), false, .light, "zh-Hans", false),
            ("vault-final-dark", CGSize(width: 393, height: 852), false, .dark, "zh-Hans", false),
            ("vault-final-cosmic", CGSize(width: 393, height: 852), false, .dark, "zh-Hans", true),
            ("vault-final-wide", CGSize(width: 834, height: 500), true, .dark, "en", false)
        ]

        let std = UserDefaults.standard
        let oldEnabled = std.object(forKey: "appearance.background.enabled")
        let oldStyle = std.object(forKey: "appearance.background.style")
        let oldPalette = std.object(forKey: "appearance.background.palette")
        defer {
            if let oldEnabled { std.set(oldEnabled, forKey: "appearance.background.enabled") } else { std.removeObject(forKey: "appearance.background.enabled") }
            if let oldStyle { std.set(oldStyle, forKey: "appearance.background.style") } else { std.removeObject(forKey: "appearance.background.style") }
            if let oldPalette { std.set(oldPalette, forKey: "appearance.background.palette") } else { std.removeObject(forKey: "appearance.background.palette") }
        }

        for item in cases {
            std.set(item.gradient, forKey: "appearance.background.enabled")
            std.set(BackgroundStyle.gradient.rawValue, forKey: "appearance.background.style")
            std.set(BackgroundPalette.cosmic.rawValue, forKey: "appearance.background.palette")

            window.overrideUserInterfaceStyle = item.scheme == .dark ? .dark : .light
            let view = NavigationStack {
                FilmVaultView(filmSettings: filmSettings)
            }
            .environmentObject(curveLibrary)
            .environment(\.horizontalSizeClass, item.regular ? .regular : .compact)
            .environment(\.locale, Locale(identifier: item.locale))
            .preferredColorScheme(item.scheme)
            .appVisualDesign()

            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = item.scheme == .dark ? .dark : .light
            host.additionalSafeAreaInsets = UIEdgeInsets(
                top: 0,
                left: -baseSafe.left,
                bottom: -baseSafe.bottom,
                right: -baseSafe.right
            )
            root.addChild(host)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            host.view.frame = CGRect(origin: .zero, size: item.size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(160))
            host.view.layoutIfNeeded()

            XCTAssertEqual(host.view.bounds.size, item.size)
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            XCTAssertNotNil(image.pngData())
            let attachment = XCTAttachment(image: image)
            attachment.name = item.name
            attachment.lifetime = .keepAlways
            add(attachment)

            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
    }
}
