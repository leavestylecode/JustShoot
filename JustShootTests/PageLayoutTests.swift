import SwiftUI
import XCTest
@testable import JustShoot

final class PageLayoutTests: XCTestCase {
    @MainActor
    func testLongCurveNameExpandsItsRowInANarrowList() async throws {
        let suite = "curve-row-layout-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = FilmCurveLibrary(defaults: defaults)
        for preset in CurvePreset.allCases where preset != .none {
            library.setBuiltIn(preset, isVisible: false)
        }
        XCTAssertTrue(library.add(CustomFilmCurve(name: String(repeating: "山间晨光", count: 10))))

        let window = UIWindow(windowScene: try await TestWindowScene.foreground())
        let host = UIHostingController(rootView: NavigationStack { FilmCurveLibraryView() }
            .environmentObject(library).appVisualDesign().frame(width: 320))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()

        func collection(in view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView { return list }
            return view.subviews.lazy.compactMap { collection(in: $0) }.first
        }
        let list = try XCTUnwrap(collection(in: host.view))
        let section = try XCTUnwrap((0..<list.numberOfSections).first { list.numberOfItems(inSection: $0) == 2 })
        let short = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 0, section: section)))
        let long = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 1, section: section)))
        XCTAssertGreaterThanOrEqual(short.bounds.height, 44)
        XCTAssertGreaterThan(long.bounds.height, short.bounds.height)
    }

    func testHomeAddsReadableColumnsAsIPadWindowWidens() {
        for (width, expected) in [(CGFloat(744), 3), (768, 3), (834, 4), (1032, 5), (1194, 6), (1376, 6)] {
            let columns = PageLayout.homeColumns(width: width, isRegular: true)
            XCTAssertEqual(columns, expected)
            let tileWidth = (width - 48 - CGFloat(columns - 1) * 14) / CGFloat(columns)
            XCTAssertGreaterThanOrEqual(tileWidth, 176)
        }
        XCTAssertEqual(PageLayout.homeColumns(width: 393, isRegular: false), 3)
        XCTAssertEqual(PageLayout.homeColumns(width: 320, isRegular: false), 2)
        XCTAssertEqual(PageLayout.homeColumns(width: 834, isRegular: true, scale: 2), 2)
    }

    func testHomeUsesWidthBeyondTheReadingGridLimit() {
        let cappedColumns = PageLayout.homeColumns(width: PageLayout.browseWidth, isRegular: true)
        let fullWidthColumns = PageLayout.homeColumns(width: 1194, isRegular: true)
        XCTAssertGreaterThan(fullWidthColumns, cappedColumns)
        XCTAssertEqual(fullWidthColumns, 6)
    }

    func testLandscapeDetailsRequireRoomForBothColumns() {
        XCTAssertTrue(PageLayout.usesLandscapeColumns(in: CGSize(width: 1194, height: 744), isRegular: true))
        XCTAssertTrue(PageLayout.usesLandscapeColumns(in: CGSize(width: 820, height: 620), isRegular: true))
        for size in [CGSize(width: 834, height: 1094), CGSize(width: 1032, height: 1276), CGSize(width: 600, height: 450)] {
            XCTAssertFalse(PageLayout.usesLandscapeColumns(in: size, isRegular: true))
        }
        XCTAssertFalse(PageLayout.usesLandscapeColumns(in: CGSize(width: 1194, height: 744), isRegular: false))
    }

    func testBookFoldSeparatesLeftAndRightPanes() throws {
        let division = try XCTUnwrap(DisplayDivision(size: CGSize(width: 900, height: 650),
            fold: CGRect(x: 432, y: -12, width: 36, height: 680)))
        XCTAssertEqual(division.first, CGRect(x: 0, y: 0, width: 432, height: 650))
        XCTAssertEqual(division.second, CGRect(x: 468, y: 0, width: 432, height: 650))
    }

    func testTabletopFoldSeparatesUpperAndLowerPanes() throws {
        let division = try XCTUnwrap(DisplayDivision(size: CGSize(width: 650, height: 900),
            fold: CGRect(x: -12, y: 432, width: 680, height: 36)))
        XCTAssertEqual(division.first, CGRect(x: 0, y: 0, width: 650, height: 432))
        XCTAssertEqual(division.second, CGRect(x: 0, y: 468, width: 650, height: 432))
    }

    func testFoldOutsideAChildViewDoesNotSplitItsLayout() {
        XCTAssertNil(DisplayDivision(size: CGSize(width: 400, height: 300),
            fold: CGRect(x: 0, y: 305, width: 400, height: 30)))
    }

    func testExpandedCameraCentersPreviewInAvailableSpaceAboveCaptureDeck() {
        for size in [CGSize(width: 900, height: 650), CGSize(width: 650, height: 900)] {
            let workspace = CameraWorkspaceGeometry(size: size, fold: nil)
            for aspect in [3.0 / 4.0, 4.0 / 3.0] {
                let preview = workspace.preview(aspect: aspect)
                XCTAssertEqual(preview.midX, size.width / 2, accuracy: 0.001)
                XCTAssertEqual(preview.width / preview.height, aspect, accuracy: 0.001)
                XCTAssertEqual(preview.midY, (workspace.stage.minY + workspace.captureDeck.minY) / 2, accuracy: 0.001)
                XCTAssertGreaterThanOrEqual(preview.minY, workspace.stage.minY)
                XCTAssertLessThanOrEqual(preview.maxY, workspace.captureDeck.minY)
            }
            XCTAssertLessThan(workspace.picker(height: 172).maxY, workspace.captureDeck.minY)
        }
    }

    func testBookCameraKeepsPhotoReviewOnTheLeftAndShootingOnTheRight() throws {
        let fold = try XCTUnwrap(DisplayDivision(size: CGSize(width: 900, height: 650),
            fold: CGRect(x: 432, y: 0, width: 36, height: 650)))
        let workspace = CameraWorkspaceGeometry(size: CGSize(width: 900, height: 650), fold: fold)
        XCTAssertEqual(workspace.photoReview, fold.first)
        XCTAssertTrue(fold.second.contains(workspace.preview(aspect: 3.0 / 4.0)))
        XCTAssertTrue(fold.second.contains(workspace.captureDeck))
        XCTAssertTrue(fold.second.contains(workspace.picker(height: 172)))
    }

    func testTabletopCameraKeepsOneWidePreviewAboveTheFoldForBothCaptureDirections() throws {
        let size = CGSize(width: 650, height: 900)
        let fold = try XCTUnwrap(DisplayDivision(size: size, fold: CGRect(x: 0, y: 432, width: 650, height: 36)))
        let workspace = CameraWorkspaceGeometry(size: size, fold: fold)
        let preview = workspace.preview(aspect: 4.0 / 3.0)
        XCTAssertNil(workspace.photoReview)
        XCTAssertEqual(preview, workspace.preview(aspect: 3.0 / 4.0))
        XCTAssertEqual(preview.width / preview.height, 4.0 / 3.0, accuracy: 0.001)
        XCTAssertTrue(fold.first.contains(preview))
        XCTAssertEqual(workspace.controls, fold.second)
    }

    func testExpandedDuoEditorCentersThePreviewBetweenToolColumns() {
        let landscape = CGSize(width: 900, height: 650)
        let layout = PhotoEditorWorkspaceGeometry(size: landscape, fold: nil, roomy: true, expandedSideTools: true)
        let frames = layout.frames(headerHeight: 68, controlsHeight: 190)
        XCTAssertEqual(frames.preview.midX, landscape.width / 2)
        XCTAssertGreaterThan(frames.preview.minY, frames.actions.maxY)
        XCTAssertEqual(frames.preview.minX, layout.sideTools?.panelWidth)
        XCTAssertEqual(landscape.width - frames.preview.maxX, layout.sideTools?.panelWidth)
    }

    func testFoldedEditorFitsThePreviewAndToolsOnOppositeHalves() throws {
        for (size, hinge, isBook) in [
            (CGSize(width: 900, height: 650), CGRect(x: 432, y: 0, width: 36, height: 650), true),
            (CGSize(width: 650, height: 900), CGRect(x: 0, y: 432, width: 650, height: 36), false)
        ] {
            let fold = try XCTUnwrap(DisplayDivision(size: size, fold: hinge))
            let frames = PhotoEditorWorkspaceGeometry(size: size, fold: fold, roomy: true)
                .frames(headerHeight: 68, controlsHeight: 190)
            XCTAssertTrue(fold.first.contains(frames.preview))
            XCTAssertTrue(fold.second.contains(frames.tools))
            XCTAssertEqual(frames.actions.width, size.width)
            if !isBook { XCTAssertTrue(fold.second.contains(frames.actions)) }
            XCTAssertFalse(frames.preview.intersects(frames.actions))
        }
    }

    @MainActor
    func testPhotoGridDefaultAdaptsToWidth() {
        for (width, columns) in [(CGFloat(600), 3), (834, 5), (1194, 5)] {
            XCTAssertEqual(SquareGridLayout.defaultColumns(forWidth: width, isRegular: true), columns)
        }
        XCTAssertEqual(SquareGridLayout.defaultColumns(forWidth: 393, isRegular: false), 3)
        XCTAssertEqual(PageLayout.gridColumns(width: 0, minimum: 100, spacing: 10, maximum: 4), 1)
        XCTAssertEqual(PageLayout.gridColumns(width: .nan, minimum: 100, spacing: 10, maximum: 4), 1)
    }

    func testAccessibilityGridFallsBackToOneFlexibleColumnInNarrowContainers() {
        for width in [CGFloat(292), 345, 552] {
            XCTAssertEqual(PageLayout.gridColumns(width: width, minimum: 624, spacing: 14, maximum: 8), 1)
        }
        XCTAssertEqual(PageLayout.gridColumns(width: 832, minimum: 352, spacing: 14, maximum: 4), 2)
    }
}
