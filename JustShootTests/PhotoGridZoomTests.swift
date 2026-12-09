import UIKit
import SwiftData
import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class PhotoGridZoomTests: XCTestCase {
    func testZoomUsesTheFiveSupportedDensitiesAndMigratesOldPreferences() {
        XCTAssertEqual(SquareGridLayout.zoomStops, [1, 3, 5, 15, 30])
        XCTAssertEqual(SquareGridLayout.nearestStop(to: 9), 5)
        XCTAssertEqual(SquareGridLayout.nearestStop(to: 12), 15)
        XCTAssertEqual(SquareGridLayout.nearestStop(to: 40), 30)
        for columns in [1, 3, 5] {
            XCTAssertNil(SquareGridLayout(columns: columns).tapZoomColumns())
        }
    }

    private func makeGrid(count: Int, columns: Int = 5) ->
        (UICollectionView, SquareGridLayout, UICollectionViewDiffableDataSource<Int, Int>) {
        let layout = SquareGridLayout(columns: columns)
        let grid = UICollectionView(frame: CGRect(x: 0, y: 0, width: 393, height: 600), collectionViewLayout: layout)
        grid.contentInsetAdjustmentBehavior = .never
        grid.contentInset = UIEdgeInsets(top: 40, left: 0, bottom: 64, right: 0)
        grid.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "test")
        let dataSource = UICollectionViewDiffableDataSource<Int, Int>(collectionView: grid) { view, path, _ in
            view.dequeueReusableCell(withReuseIdentifier: "test", for: path)
        }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Int>()
        snapshot.appendSections([0])
        snapshot.appendItems(Array(0..<count))
        dataSource.applySnapshotUsingReloadData(snapshot)
        grid.layoutIfNeeded()
        return (grid, layout, dataSource)
    }

    func testZoomKeepsFocalPointAtSameViewportHeightFromDeepInLibrary() throws {
        let (grid, layout, dataSource) = makeGrid(count: 6_000)
        grid.contentOffset.y = 24_000
        grid.layoutIfNeeded()
        let point = CGPoint(x: 162, y: 254)
        let anchor = try XCTUnwrap(layout.anchor(at: point))
        let identifier = dataSource.itemIdentifier(for: anchor.indexPath)
        let initialSide = layout.tileSide

        for columns in [3, 1, 5, 15, 30] {
            layout.update(columns: columns, around: anchor)
            let tile = try XCTUnwrap(layout.layoutAttributesForItem(at: anchor.indexPath))
            XCTAssertEqual(tile.frame.minY + tile.frame.height * anchor.tilePoint.y - grid.contentOffset.y,
                           point.y, accuracy: 1)
            XCTAssertEqual(dataSource.itemIdentifier(for: tile.indexPath), identifier)
            XCTAssertEqual(grid.contentOffset.x, 0, accuracy: 1)
            let visible = try XCTUnwrap(layout.layoutAttributesForElements(in: grid.bounds))
            XCTAssertTrue(visible.contains { $0.indexPath == anchor.indexPath })
            XCTAssertLessThanOrEqual(visible.count, columns * (Int(ceil(grid.bounds.height / layout.geometry.pitch)) + 2))
            if columns < 5 { XCTAssertGreaterThan(tile.frame.width, initialSide) }
        }
    }

    func testZoomBlendsTwoStableArrangementsAroundTheSamePhoto() throws {
        let (grid, layout, dataSource) = makeGrid(count: 6_000)
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 4_178, section: 0),
            tilePoint: CGPoint(x: 0.35, y: 0.6), viewportPoint: CGPoint(x: 209, y: 235))
        let wide = layout.geometry(for: 15).side
        let narrow = layout.geometry(for: 30).side
        let viewport = CGRect(origin: .zero, size: grid.bounds.size)
        let leading = [15: 1, 30: 0]
        let frames = [CGFloat(0.35), 0.4, 0.5, 0.62, 0.68].map { progress in
            PhotoGridZoomPresentation(grid: layout.geometry, side: wide + (narrow - wide) * progress,
                anchor: anchor, leadingSlots: leading, viewport: viewport, insets: grid.adjustedContentInset)
        }
        let item = anchor.indexPath.item
        var previousProgress: CGFloat = 0
        for frame in frames {
            XCTAssertEqual(frame.sparse.geometry.columns, 15)
            XCTAssertEqual(frame.dense.geometry.columns, 30)
            XCTAssertGreaterThan(frame.progress, previousProgress)
            previousProgress = frame.progress
            for arrangement in [frame.sparse, frame.dense] {
                let items = arrangement.items(in: viewport)
                XCTAssertEqual(items.filter { $0 == item }.count, 1)
                let photo = arrangement.geometry.frame(for: item).applying(arrangement.transform)
                XCTAssertEqual(anchor.point(in: photo).y, anchor.viewportPoint.y, accuracy: 0.001)
                let neighbor = arrangement.geometry.frame(for: item + 1).applying(arrangement.transform)
                XCTAssertEqual(photo.maxX, neighbor.minX, accuracy: 0.001)
                let slot = arrangement.geometry.slot(for: item)
                XCTAssertEqual(slot.column, (item + leading[arrangement.geometry.columns, default: 0])
                    % arrangement.geometry.columns)
            }
        }
        XCTAssertEqual(dataSource.itemIdentifier(for: anchor.indexPath), item)
    }

    func testOverviewTilesShareDevicePixelEdges() {
        for scale: CGFloat in [2, 3] {
            for columns in SquareGridLayout.zoomStops {
                let grid = PhotoGridGeometry(width: 440, columns: columns, count: 240, displayScale: scale)
                let first = grid.frame(for: 0)
                if columns > 5 {
                    XCTAssertEqual(grid.cornerRadius, 0)
                    XCTAssertEqual(grid.spacing, 0)
                    XCTAssertEqual(grid.frame(for: columns - 1).maxX, grid.width, accuracy: 0.00001)
                    for item in 0..<columns {
                        let tile = grid.frame(for: item)
                        XCTAssertEqual(tile.maxY, grid.frame(for: item + columns).minY, accuracy: 0.00001)
                        XCTAssertEqual(tile.maxX * scale, (tile.maxX * scale).rounded(), accuracy: 0.00001)
                        if item + 1 < columns {
                            XCTAssertEqual(tile.maxX, grid.frame(for: item + 1).minX, accuracy: 0.00001)
                        }
                    }
                    // The query must retain the row where its pixel-aligned edge
                    // extends past the nominal grid position.
                    let rect = CGRect(x: 0, y: first.maxY - 0.1 / scale, width: grid.width, height: 1 / scale)
                    XCTAssertTrue(grid.items(intersecting: rect).contains(0))
                    XCTAssertTrue(grid.items(intersecting: rect).contains(columns))
                } else if columns > 1 {
                    XCTAssertGreaterThan(grid.cornerRadius, 0)
                    XCTAssertEqual(grid.frame(for: 1).minX - first.maxX, grid.spacing, accuracy: 0.00001)
                    XCTAssertEqual(grid.spacing, columns <= 3 ? 1.5 : 1)
                }
            }
        }
    }

    func testZoomBlendsGraduallyAcrossTheGestureAndTheTapTimeline() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 300)
        let dense = PhotoGridGeometry(width: viewport.width, columns: 30, count: 720, displayScale: 3)
        let sparse = PhotoGridGeometry(width: viewport.width, columns: 15, count: dense.count, displayScale: 3)
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 370, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 220, y: 150))
        let samples = (0...20).map { CGFloat($0) / 20 }
        let pinch = samples.map { fraction in
            PhotoGridZoomPresentation(grid: sparse, side: sparse.side + (dense.side - sparse.side) * fraction,
                anchor: anchor, leadingSlots: [:], viewport: viewport, insets: .zero).progress
        }
        // At the densest stop both frames are identical, so the stored
        // blend is unused. The samples immediately before it must finish the dissolve.
        XCTAssertEqual(pinch.first, 0)
        XCTAssertGreaterThan(pinch[4], 0)
        XCTAssertLessThan(pinch[16], 1)
        XCTAssertEqual(pinch[18], 1)
        for (previous, next) in zip(pinch, pinch.dropFirst().dropLast()) {
            XCTAssertGreaterThanOrEqual(next, previous)
            XCTAssertLessThanOrEqual(next - previous, 0.1)
        }

        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: dense, editing: false, insets: .zero,
            basePixels: 160, baseImages: [:], source: { _ in nil })
        let canvas = try XCTUnwrap(overlay.subviews.first)
        let tap = try samples.map { fraction in
            let movement = PhotoGridZoomTiming.tapMovement(at: fraction)
            let side = dense.side * pow(sparse.side / dense.side, movement)
            overlay.showTap(side: side, anchor: anchor, target: sparse, time: fraction)
            let incoming = try XCTUnwrap(canvas.subviews.last)
            if (0..<1).contains(incoming.layer.opacity), incoming.layer.opacity > 0 {
                let outgoingWidth = try XCTUnwrap(overlay.presentedTileWidth(forColumns: dense.columns))
                let incomingWidth = try XCTUnwrap(overlay.presentedTileWidth(forColumns: sparse.columns))
                let tolerance = 1 / dense.displayScale + 0.00001
                XCTAssertEqual(outgoingWidth, side, accuracy: tolerance)
                XCTAssertEqual(incomingWidth, side, accuracy: tolerance)
            }
            return incoming.layer.opacity
        }
        XCTAssertEqual(tap.first, 0)
        XCTAssertGreaterThan(tap[8], 0)
        XCTAssertLessThan(tap[8], 0.1)
        XCTAssertEqual(tap[18], 1)
        for (previous, next) in zip(tap, tap.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next, previous)
            XCTAssertLessThanOrEqual(next - previous, 0.13)
        }
    }

    func testDenseZoomFramesStayPaintedAcrossTileBoundaries() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 300)
        let grid = PhotoGridGeometry(width: viewport.width, columns: 30, count: 1_440, displayScale: 3)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let images = Dictionary(uniqueKeysWithValues: (0..<grid.count).map { ($0, image) })
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: grid, editing: false, insets: .zero,
            basePixels: 160, baseImages: images, source: { _ in nil })
        overlay.overrideUserInterfaceStyle = .dark
        overlay.backgroundColor = .black
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 770, section: 0),
            tilePoint: CGPoint(x: 0.41, y: 0.51), viewportPoint: CGPoint(x: 221, y: 151))
        let target = PhotoGridGeometry(width: grid.width, columns: 15, count: grid.count, displayScale: grid.displayScale)
        let region = CGRect(x: 100, y: 80, width: 240, height: 140)
        for fraction: CGFloat in [0, 0.23, 0.46, 0.69, 0.82, 1] {
            let side = grid.side + (target.side - grid.side) * fraction
            overlay.show(side: side, anchor: anchor, leadingSlots: [:])
            try assertNoDarkPixels(in: overlay, region: region, scale: grid.displayScale)
            overlay.showTap(side: side, anchor: anchor, target: target, time: fraction)
            try assertNoDarkPixels(in: overlay, region: region, scale: grid.displayScale)
        }
    }

    func testZoomGapsShowTheSamePageColorDuringPinchTapAndHandoff() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 300)
        let dense = PhotoGridGeometry(width: viewport.width, columns: 15, count: 720, displayScale: 3)
        let browsing = PhotoGridGeometry(width: viewport.width, columns: 3, count: dense.count, displayScale: 3)
        let next = PhotoGridGeometry(width: viewport.width, columns: 5, count: dense.count, displayScale: 3)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let images = Dictionary(uniqueKeysWithValues: (0..<dense.count).map { ($0, image) })
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: dense, editing: false, insets: .zero,
            basePixels: 160, baseImages: images, source: { _ in nil })
        overlay.backgroundColor = UIColor(red: 0.12, green: 0.2, blue: 0.3, alpha: 1)
        let pageColor = try pixel(in: overlay, at: CGPoint(x: 10, y: 10))
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 370, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 220, y: 150))
        func gap(after tile: CGRect, width: CGFloat) -> CGPoint {
            CGPoint(x: tile.maxX + width / 2, y: tile.midY)
        }

        // Check the single arrangement and a pinch frame with two different
        // arrangements, where the back photos would otherwise fill the front gaps.
        for side in [browsing.side, browsing.side + (next.side - browsing.side) * 0.10] {
            overlay.show(side: side, anchor: anchor, leadingSlots: [:])
            let front = PhotoGridZoomFrame(geometry: browsing, side: side,
                anchor: anchor, viewport: viewport, insets: .zero)
            let tile = front.tileFrame(for: anchor.indexPath.item)
            XCTAssertEqual(try pixel(in: overlay, at: gap(after: tile, width: browsing.spacing * front.scale)), pageColor)
            XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: tile.midX, y: tile.midY)), [255, 255, 255, 255])
        }

        // The old dense grid is still present while the new gaps fade into view.
        for progress: CGFloat in [0.77, 0.9] {
            let motion = PhotoGridZoomTiming.tapMovement(at: progress)
            let side = dense.side * pow(browsing.side / dense.side, motion)
            overlay.showTap(side: side, anchor: anchor, target: browsing, time: progress)
            let incoming = PhotoGridZoomFrame(geometry: browsing, side: side,
                anchor: anchor, viewport: viewport, insets: .zero)
            let tile = incoming.tileFrame(for: anchor.indexPath.item)
            let color = try pixel(in: overlay, at: gap(after: tile, width: browsing.spacing * incoming.scale))
            if progress == 0.9 {
                XCTAssertEqual(color, pageColor)
            } else {
                XCTAssertGreaterThan(color[0], pageColor[0])
                XCTAssertLessThan(color[0], 255)
            }
        }

        overlay.show(side: dense.side, anchor: anchor, leadingSlots: [:])
        try assertNoDarkPixels(in: overlay, region: CGRect(x: 100, y: 80, width: 240, height: 140), scale: 3)

        let settledTile = browsing.frame(for: anchor.indexPath.item)
        let settled = CGRect(x: 0, y: settledTile.midY - anchor.viewportPoint.y,
                             width: viewport.width, height: viewport.height)
        let backdrop = try XCTUnwrap(overlay.detachBackdrop(in: settled, geometry: browsing, insets: .zero))
        let page = UIView(frame: viewport)
        page.backgroundColor = overlay.backgroundColor
        page.addSubview(backdrop)
        backdrop.frame = backdrop.frame.offsetBy(dx: -settled.minX, dy: -settled.minY)
        let localTile = settledTile.offsetBy(dx: -settled.minX, dy: -settled.minY)
        XCTAssertEqual(try pixel(in: page, at: gap(after: localTile, width: browsing.spacing)), pageColor)
        try assertPainted(page, at: CGPoint(x: localTile.midX, y: localTile.midY))
    }

    private func assertNoDarkPixels(in view: UIView, region: CGRect, scale: CGFloat,
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        view.layoutIfNeeded()
        let width = Int(region.width * scale)
        let height = Int(region.height * scale)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -region.minX, y: -region.minY)
        view.layer.render(in: context)
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let darkest = stride(from: 0, to: width * height * 4, by: 4).lazy.map { bytes[$0] }.min()
        XCTAssertGreaterThan(darkest ?? 0, 225, file: file, line: line)
    }

    func testPinchKeepsBothArrangementsCenteredAcrossDensityChanges() {
        let grid = PhotoGridGeometry(width: 440, columns: 3, count: 1_446)
        let viewport = CGRect(x: 24, y: 0, width: grid.width, height: 956)
        let stops = SquareGridLayout.zoomStops
        for pair in zip(stops, stops.dropFirst()) {
            let first = PhotoGridGeometry(width: grid.width, columns: pair.0, count: grid.count).side
            let second = PhotoGridGeometry(width: grid.width, columns: pair.1, count: grid.count).side
            for x in [viewport.minX + 30, viewport.maxX - 30] {
                let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 550, section: 0),
                    tilePoint: CGPoint(x: 0.34, y: 0.5), viewportPoint: CGPoint(x: x, y: 390))
                for progress in [CGFloat(0), 0.25, 0.5, 0.75, 1] {
                    let frame = PhotoGridZoomPresentation(grid: grid, side: first + (second - first) * progress,
                        anchor: anchor, leadingSlots: [pair.0: 0, pair.1: pair.1 / 2],
                        viewport: viewport, insets: .zero)
                    for arrangement in [frame.sparse, frame.dense] {
                        let center = CGPoint(x: grid.width / 2, y: 0).applying(arrangement.transform)
                        XCTAssertEqual(center.x, viewport.midX, accuracy: 0.001)
                    }
                }
            }
        }
    }

    func testColdZoomPaintsTopAndBottomOnTheFirstFrameAndDuringHandoff() throws {
        let viewport = CGRect(x: 0, y: 2_400, width: 440, height: 956)
        let grid = PhotoGridGeometry(width: viewport.width, columns: 5, count: 1_446)
        let dense = PhotoGridGeometry(width: viewport.width, columns: 15, count: grid.count)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor(red: 0.8, green: 0.4, blue: 0.2, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: grid, editing: false, insets: .zero,
            basePixels: 160, baseImages: [610: image], source: { _ in nil })
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 610, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 130, y: 430))
        overlay.show(side: dense.side, anchor: anchor, leadingSlots: [:])
        let settled = CGRect(origin: CGPoint(x: 0, y: 900), size: viewport.size)
        for y in [CGFloat(24), viewport.height - 24] {
            try assertPainted(overlay, at: CGPoint(x: viewport.midX, y: y))
        }
        let backdrop = try XCTUnwrap(overlay.detachBackdrop(in: settled, geometry: dense, insets: .zero))
        XCTAssertEqual(backdrop.frame, settled)
        for y in [CGFloat(24), viewport.height - 24] {
            try assertPainted(backdrop, at: CGPoint(x: viewport.midX, y: y))
        }
    }

    private func assertPainted(_ view: UIView, at point: CGPoint, file: StaticString = #filePath,
                               line: UInt = #line) throws {
        let bytes = try pixel(in: view, at: point)
        XCTAssertGreaterThan(bytes[0], 130, file: file, line: line)
        XCTAssertEqual(bytes[3], 255, file: file, line: line)
    }

    private func pixel(in view: UIView, at point: CGPoint) throws -> [UInt8] {
        view.layoutIfNeeded()
        let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        pixel.translateBy(x: 0.5, y: 0.5)
        pixel.scaleBy(x: 3, y: 3)
        pixel.translateBy(x: -point.x, y: -point.y)
        view.layer.render(in: pixel)
        let bytes = try XCTUnwrap(pixel.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: 4))
    }

    func testChangingDensityChoosesCloserColumnAndMatchesTheSettledLayout() throws {
        let (grid, layout, dataSource) = makeGrid(count: 6_000)
        let path = IndexPath(item: 4_167, section: 0)
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
        let oldFrame = try XCTUnwrap(layout.layoutAttributesForItem(at: path)?.frame)
        let point = CGPoint(x: oldFrame.midX, y: oldFrame.midY - grid.bounds.minY)
        var anchor = try XCTUnwrap(layout.anchor(at: point))
        let leadingSlots = layout.zoomLeadingSlots(for: anchor)
        let leading = try XCTUnwrap(leadingSlots[3])
        XCTAssertEqual(leading, 1)
        let unaligned = layout.geometry(for: 3, leadingSlots: 0).frame(for: path.item)
        let aligned = layout.geometry(for: 3, leadingSlots: leading).frame(for: path.item)
        XCTAssertLessThan(abs(aligned.midX - oldFrame.midX), abs(unaligned.midX - oldFrame.midX))
        anchor.viewportPoint.y = layout.alignedViewportY(for: anchor, columns: 3, leadingSlots: leading)
        let viewport = CGRect(origin: .zero, size: grid.bounds.size)
        let target = layout.geometry(for: 3, leadingSlots: leading)
        let settled = PhotoGridZoomFrame(geometry: target, side: target.side,
            anchor: anchor, viewport: viewport, insets: grid.adjustedContentInset)

        layout.update(columns: 3, leadingSlots: leading, around: anchor)
        let finalFrame = try XCTUnwrap(layout.layoutAttributesForItem(at: path)?.frame)
            .offsetBy(dx: -grid.bounds.minX, dy: -grid.bounds.minY)
        let focus = target.frame(for: path.item).applying(settled.transform)
        XCTAssertEqual(focus.minX, finalFrame.minX, accuracy: 0.001)
        // UIKit rounds the scroll position to a display pixel.
        let pixel = 1 / max(1, grid.traitCollection.displayScale)
        XCTAssertEqual(focus.minY, finalFrame.minY, accuracy: pixel)
        XCTAssertEqual(focus.width, finalFrame.width, accuracy: 0.001)
        XCTAssertEqual(dataSource.itemIdentifier(for: path), 4_167)
        for item in settled.items(in: viewport) {
            let resting = layout.geometry.frame(for: item).offsetBy(dx: -grid.bounds.minX, dy: -grid.bounds.minY)
            let preview = target.frame(for: item).applying(settled.transform)
            XCTAssertEqual(preview.minX, resting.minX, accuracy: pixel)
            XCTAssertEqual(preview.minY, resting.minY, accuracy: pixel)
        }
    }

    func testZoomApproachesTheNewestEdgeBeforeTheLayoutSettles() throws {
        let (grid, layout, dataSource) = makeGrid(count: 600)
        let viewport = CGRect(origin: .zero, size: grid.bounds.size)
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 593, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 100, y: 250))
        let geometry = layout.geometry(for: 5)
        for side in [geometry.side * 0.85, geometry.side, geometry.side * 1.09] {
            let frame = PhotoGridZoomFrame(geometry: geometry, side: side, anchor: anchor,
                viewport: viewport, insets: grid.adjustedContentInset)
            let last = geometry.frame(for: 599).applying(frame.transform)
            XCTAssertEqual(last.maxY, viewport.maxY - grid.adjustedContentInset.bottom, accuracy: 0.001)
            XCTAssertTrue(frame.items(in: viewport).contains(599))
        }
        XCTAssertEqual(dataSource.itemIdentifier(for: anchor.indexPath), 593)
    }

    func testShortLibraryUsesLegalScrollBoundsWithSelectionPreserved() throws {
        let (grid, layout, dataSource) = makeGrid(count: 6, columns: 1)
        grid.allowsSelectionDuringEditing = true
        grid.isEditing = true
        let item = IndexPath(item: 5, section: 0)
        grid.selectItem(at: item, animated: false, scrollPosition: .bottom)
        XCTAssertEqual(grid.indexPathsForSelectedItems, [item])
        grid.layoutIfNeeded()
        let oldTile = try XCTUnwrap(layout.layoutAttributesForItem(at: item)).frame
        let anchor = SquareGridLayout.Anchor(indexPath: item, tilePoint: CGPoint(x: 0.5, y: 0.5),
            viewportPoint: CGPoint(x: oldTile.midX, y: oldTile.midY - grid.contentOffset.y))
        XCTAssertNil(layout.zoomLeadingSlots(for: anchor)[15])
        layout.update(columns: 15, around: anchor)

        let tile = try XCTUnwrap(layout.layoutAttributesForItem(at: item))
        XCTAssertLessThanOrEqual(tile.frame.maxX, grid.bounds.width)
        XCTAssertEqual(grid.contentOffset.y, -layout.insets(for: 15).top, accuracy: 0.5)
        XCTAssertEqual(grid.indexPathsForSelectedItems, [item])
        XCTAssertEqual(dataSource.itemIdentifier(for: item), 5)
    }

    func testAccessibilityCanZoomOneStepAroundTheFocusedCell() throws {
        let (grid, layout, dataSource) = makeGrid(count: 100)
        let zoom = PhotoGridZoom()
        zoom.install(in: grid, layout: layout)
        defer { zoom.uninstall() }
        var chosen: Int?
        zoom.onChooseColumns = { chosen = $0 }
        let cell = try XCTUnwrap(grid.cellForItem(at: IndexPath(item: 12, section: 0)))
        XCTAssertTrue(zoom.adjust(in: cell, by: -1))
        zoom.completeImmediately()
        XCTAssertEqual(chosen, 3)
        XCTAssertEqual(layout.columns, 3)
        XCTAssertEqual(dataSource.itemIdentifier(for: IndexPath(item: 12, section: 0)), 12)
    }

    func testZoomActionsStepThroughTheNewOverviewDensities() throws {
        let (grid, layout, dataSource) = makeGrid(count: 6_000, columns: 5)
        let path = IndexPath(item: 4_167, section: 0)
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
        let zoom = PhotoGridZoom()
        zoom.install(in: grid, layout: layout)
        defer { zoom.uninstall() }

        for (step, columns) in [(1, 15), (1, 30), (-1, 15), (-1, 5)] {
            let cell = try XCTUnwrap(grid.cellForItem(at: path))
            XCTAssertTrue(zoom.adjust(in: cell, by: step))
            zoom.completeImmediately()
            XCTAssertEqual(layout.columns, columns)
            XCTAssertEqual(dataSource.itemIdentifier(for: path), 4_167)
            XCTAssertNotNil(grid.cellForItem(at: path))
            if columns == 30 {
                let focused = try XCTUnwrap(grid.cellForItem(at: path))
                XCTAssertFalse(zoom.adjust(in: focused, by: 1))
            }
        }
    }

    func testTapFromDensestOverviewMagnifiesInTwoStepsBeforeOpeningThePhoto() async throws {
        let photos = (0..<720).map { _ in Photo(assetLocalIdentifier: nil, imageData: nil) }
        let catalog = PhotoGalleryCatalog(photos)
        var preferredColumns = 30
        var opened: [UUID] = []
        let parent = PhotoGridView(catalog: catalog, defaultColumns: 3,
            zoomColumns: Binding(get: { preferredColumns }, set: { preferredColumns = $0 }),
            isSelecting: .constant(false), selectedPhotos: .constant([]), onOpen: { opened.append($0.id) })
        let coordinator = parent.makeCoordinator()
        let layout = SquareGridLayout(columns: preferredColumns)
        let grid = PhotoGridCollectionView(frame: CGRect(x: 0, y: 0, width: 440, height: 720),
                                           collectionViewLayout: layout)
        grid.register(PhotoCell.self, forCellWithReuseIdentifier: PhotoCell.reuseID)
        grid.delegate = coordinator
        coordinator.installZoom(in: grid, layout: layout)
        defer { coordinator.zoom.uninstall() }
        coordinator.makeDataSource(for: grid)
        coordinator.apply(catalog, animating: false)
        grid.layoutIfNeeded()

        let path = IndexPath(item: 388, section: 0)
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
        XCTAssertTrue(grid.visibleCells.isEmpty)
        XCTAssertGreaterThan(grid.overviewCanvas.mountedBandCount, 0)
        let initialAttributes = try XCTUnwrap(layout.layoutAttributesForItem(at: path) as? PhotoGridLayoutAttributes)
        XCTAssertEqual(initialAttributes.thumbnailCornerRadius, 0)
        let tapY = initialAttributes.frame.midY - grid.bounds.minY
        for columns in [15, 5] {
            let startColumns = layout.columns
            let startSide = layout.tileSide
            let endSide = layout.geometry(for: columns).side
            XCTAssertTrue(coordinator.collectionView(grid, shouldSelectItemAt: path))
            coordinator.collectionView(grid, didSelectItemAt: path)
            XCTAssertTrue(coordinator.zoom.isPresentingOverlay)
            XCTAssertEqual(coordinator.zoom.presentedSide, startSide)
            let overlay = try XCTUnwrap(grid.subviews.compactMap { $0 as? PhotoGridZoomOverlay }.first)
            let canvas = try XCTUnwrap(overlay.subviews.first)
            let underlay = try XCTUnwrap(canvas.subviews.first)
            XCTAssertEqual(canvas.subviews.count, 2)
            XCTAssertEqual(underlay.subviews.count, 2)
            let outgoing = try XCTUnwrap(underlay.subviews.last)
            let incoming = try XCTUnwrap(canvas.subviews.last)
            XCTAssertEqual(outgoing.layer.opacity, 1)
            XCTAssertEqual(incoming.layer.opacity, 0)
            try await waitUntil {
                coordinator.zoom.isPresentingOverlay && (0.1...0.9).contains(incoming.layer.opacity)
            }
            let side = try XCTUnwrap(coordinator.zoom.presentedSide)
            XCTAssertGreaterThan(side, startSide)
            XCTAssertLessThan(side, endSide)
            XCTAssertTrue(coordinator.zoom.isPresentingOverlay)
            XCTAssertTrue(canvas.subviews.last === incoming)
            XCTAssertTrue(underlay.subviews.last === outgoing)
            XCTAssertEqual(outgoing.layer.opacity, 1)
            XCTAssertEqual(layout.columns, startColumns)
            XCTAssertEqual(preferredColumns, startColumns)
            try await waitUntil { !coordinator.zoom.isZooming && preferredColumns == columns }
            XCTAssertEqual(layout.columns, columns)
            XCTAssertTrue(opened.isEmpty)
            let settledAttributes = try XCTUnwrap(layout.layoutAttributesForItem(at: path) as? PhotoGridLayoutAttributes)
            XCTAssertEqual(settledAttributes.thumbnailCornerRadius, layout.geometry.cornerRadius)
            XCTAssertEqual(settledAttributes.frame.midY - grid.bounds.minY, tapY, accuracy: 1)
            if SquareGridLayout.coversHeader(columns: columns) {
                XCTAssertTrue(grid.visibleCells.isEmpty)
                XCTAssertGreaterThan(grid.overviewCanvas.mountedBandCount, 0)
            } else {
                let cell = try XCTUnwrap(grid.cellForItem(at: path) as? PhotoCell)
                XCTAssertEqual(cell.photoID, photos[path.item].id)
                XCTAssertEqual(cell.thumbnailCornerRadius, layout.geometry.cornerRadius)
                XCTAssertEqual(cell.frame.midY - grid.bounds.minY, tapY, accuracy: 1)
            }
        }
        coordinator.collectionView(grid, didSelectItemAt: path)
        XCTAssertEqual(opened, [photos[path.item].id])
    }

    func testPinchSnapsToSmallestOverviewAndReturnsToLargerThumbnails() async throws {
        let (grid, layout, dataSource) = makeGrid(count: 6_000, columns: 15)
        let path = IndexPath(item: 4_167, section: 0)
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        grid.layoutIfNeeded()
        let zoom = PhotoGridZoom()
        zoom.install(in: grid, layout: layout)
        defer { zoom.uninstall() }
        let pinch = SimulatedPinch()

        for (scale, columns) in [(CGFloat(0.55), 30), (CGFloat(2.2), 15)] {
            let tile = try XCTUnwrap(layout.layoutAttributesForItem(at: path)?.frame)
            pinch.viewportPoint = CGPoint(x: tile.midX - grid.bounds.minX, y: tile.midY - grid.bounds.minY)
            pinch.phase = .began
            pinch.scale = 1
            zoom.pinchChanged(pinch)
            pinch.phase = .changed
            pinch.scale = scale
            zoom.pinchChanged(pinch)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(zoom.presentedSide), layout.geometry(for: 30).side)
            pinch.phase = .ended
            zoom.pinchChanged(pinch)
            try await waitUntil { !zoom.isZooming }
            XCTAssertEqual(layout.columns, columns)
            XCTAssertNotNil(grid.cellForItem(at: path))
            XCTAssertTrue(grid.panGestureRecognizer.isEnabled)
            XCTAssertEqual(dataSource.itemIdentifier(for: path), 4_167)
        }
    }

    func testPinchTracksScaleAndRestoresOneFingerScrollingOnRelease() async throws {
        let (grid, layout, dataSource) = makeGrid(count: 600)
        grid.contentOffset.y = 2_000
        grid.layoutIfNeeded()
        let zoom = PhotoGridZoom()
        zoom.install(in: grid, layout: layout)
        defer { zoom.uninstall() }
        var chosenColumns: Int?
        zoom.onChooseColumns = { chosenColumns = $0 }
        let pinch = SimulatedPinch()
        let anchor = try XCTUnwrap(layout.anchor(at: pinch.viewportPoint))
        let photo = dataSource.itemIdentifier(for: anchor.indexPath)
        let startSide = layout.tileSide

        pinch.phase = .began
        zoom.pinchChanged(pinch)
        XCTAssertFalse(grid.panGestureRecognizer.isEnabled)
        pinch.phase = .changed
        pinch.scale = 1.3
        zoom.pinchChanged(pinch)
        XCTAssertEqual(try XCTUnwrap(zoom.presentedSide), startSide * 1.3, accuracy: 0.001)
        XCTAssertTrue(zoom.isPresentingOverlay)
        XCTAssertEqual(layout.columns, 5, "The collection view should only reflow at the end of the gesture")
        pinch.scale = 1.75
        zoom.pinchChanged(pinch)
        XCTAssertEqual(try XCTUnwrap(zoom.presentedSide), startSide * 1.75, accuracy: 0.001)
        XCTAssertNil(chosenColumns)
        pinch.phase = .ended
        zoom.pinchChanged(pinch)
        XCTAssertTrue(grid.panGestureRecognizer.isEnabled)
        XCTAssertEqual(chosenColumns, 3)
        try await waitUntil { !zoom.isZooming }
        XCTAssertEqual(layout.columns, 3)
        XCTAssertFalse(zoom.isPresentingOverlay)
        XCTAssertEqual(dataSource.itemIdentifier(for: anchor.indexPath), photo)
        XCTAssertNotNil(grid.cellForItem(at: anchor.indexPath))
    }

    func testReversingDuringSettleStartsAtThePresentedZoom() async throws {
        let (grid, layout, dataSource) = makeGrid(count: 600)
        let zoom = PhotoGridZoom()
        zoom.install(in: grid, layout: layout)
        defer { zoom.uninstall() }
        let pinch = SimulatedPinch()
        pinch.phase = .began
        zoom.pinchChanged(pinch)
        pinch.phase = .changed
        pinch.scale = 1.27
        zoom.pinchChanged(pinch)
        pinch.phase = .ended
        zoom.pinchChanged(pinch)
        let visibleSide = try XCTUnwrap(zoom.presentedSide)
        pinch.phase = .began
        pinch.scale = 1
        zoom.pinchChanged(pinch)
        XCTAssertEqual(zoom.presentedSide, visibleSide)
        pinch.phase = .changed
        pinch.scale = 0.79
        zoom.pinchChanged(pinch)
        XCTAssertEqual(try XCTUnwrap(zoom.presentedSide), visibleSide * 0.79, accuracy: 0.001)
        pinch.phase = .ended
        zoom.pinchChanged(pinch)
        try await waitUntil { !zoom.isZooming }
        XCTAssertEqual(layout.columns, 5)
        XCTAssertTrue(grid.panGestureRecognizer.isEnabled)
        XCTAssertFalse(zoom.isPresentingOverlay)
        withExtendedLifetime(dataSource) {}
    }

    func testPinchIgnoresHorizontalFingerDriftAtBothZoomDirections() throws {
        let (grid, layout, dataSource) = makeGrid(count: 600)
        grid.contentOffset.y = 2_000
        grid.layoutIfNeeded()
        let zoom = PhotoGridZoom()
        zoom.install(in: grid, layout: layout)
        defer { zoom.uninstall() }
        let pinch = SimulatedPinch()
        let start = pinch.viewportPoint
        pinch.phase = .began
        zoom.pinchChanged(pinch)
        pinch.phase = .changed

        for scale in [CGFloat(1.3), CGFloat(0.8)] {
            pinch.scale = scale
            pinch.viewportPoint = start
            zoom.pinchChanged(pinch)
            let overlay = try XCTUnwrap(grid.subviews.compactMap { $0 as? PhotoGridZoomOverlay }.first)
            let canvas = try XCTUnwrap(overlay.subviews.first)
            let underlay = try XCTUnwrap(canvas.subviews.first)
            let arrangements = Array(underlay.subviews.dropFirst()) + canvas.subviews.dropFirst()
            XCTAssertFalse(arrangements.isEmpty)
            let positions = arrangements.map { $0.layer.position }
            let transforms = arrangements.map(\.transform)
            let tiles = arrangements.map(\.subviews)
            let bandFrames = arrangements.map { ($0.layer.sublayers ?? []).map(\.frame) }
            XCTAssertTrue(arrangements.allSatisfy { !$0.subviews.isEmpty || !($0.layer.sublayers ?? []).isEmpty })
            for x in [CGFloat(30), CGFloat(330)] {
                pinch.viewportPoint.x = x
                zoom.pinchChanged(pinch)
                XCTAssertEqual(arrangements.map { $0.layer.position }, positions)
                XCTAssertEqual(arrangements.map(\.transform), transforms)
                XCTAssertEqual(arrangements.map(\.subviews), tiles)
                XCTAssertEqual(arrangements.map { ($0.layer.sublayers ?? []).map(\.frame) }, bandFrames)
                XCTAssertEqual(Array(underlay.subviews.dropFirst()) + canvas.subviews.dropFirst(), arrangements)
            }
        }
        zoom.completeImmediately()
        XCTAssertEqual(grid.contentOffset.x, 0)
        XCTAssertEqual(dataSource.itemIdentifier(for: IndexPath(item: 0, section: 0)), 0)
    }

    func testHostedGalleryCoversTheHeaderOnlyAtOverviewDensities() async throws {
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let suite = "gallery-header-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(15, forKey: "gallery.density")
        for _ in 0..<840 { container.mainContext.insert(Photo(assetLocalIdentifier: nil, imageData: nil)) }
        try container.mainContext.save()
        let root = UIHostingController(rootView: TabView(selection: .constant(MainTab.photos)) {
            Color.clear.mainTabItem(.films)
            NavigationStack { GalleryView(isRevealed: false) }.mainTabItem(.photos)
        }.keepTabBarExpanded().galleryViewerHost().defaultAppStorage(defaults)
            .preferredColorScheme(.dark).modelContainer(container))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            defaults.removePersistentDomain(forName: suite)
        }
        try await waitUntil { self.grid(in: root.view)?.numberOfItems(inSection: 0) == 840 }
        let grid = try XCTUnwrap(grid(in: root.view) as? PhotoGridCollectionView)
        let layout = try XCTUnwrap(grid.collectionViewLayout as? SquareGridLayout)
        let first = IndexPath(item: 0, section: 0)
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        try await waitUntil { !grid.visibleCells.isEmpty || grid.overviewCanvas.mountedBandCount > 0 }
        let browsingInset = layout.insets(for: 5).top
        XCTAssertGreaterThan(browsingInset, 0)
        for columns in [15, 30, 5, 3, 1, 15] {
            layout.update(columns: columns, around: nil)
            grid.contentOffset.y = -grid.adjustedContentInset.top
            grid.layoutIfNeeded()
            let attributes = try XCTUnwrap(layout.layoutAttributesForItem(at: first))
            let top = attributes.frame.minY - grid.bounds.minY
            XCTAssertEqual(top, columns > 5 ? 0 : browsingInset, accuracy: 1)
            if columns > 5 {
                XCTAssertTrue(grid.visibleCells.isEmpty)
                XCTAssertGreaterThan(grid.overviewCanvas.mountedBandCount, 0)
                grid.overviewCanvas.seedAllVisible(with: sample)
            } else {
                let tile = try XCTUnwrap(grid.cellForItem(at: first))
                XCTAssertEqual(tile.frame.minY - grid.bounds.minY, browsingInset, accuracy: 1)
                for case let visible as PhotoCell in grid.visibleCells { visible.seedZoomThumbnail(sample) }
            }
            if [5, 30].contains(columns) { capture("gallery-header-\(columns)-columns", in: root.view) }
        }
    }

    func testHostedGallerySettlesAndKeepsLoadedThumbnails() async throws {
        let scene = try await TestWindowScene.foreground()
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let suite = "gallery-zoom-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let samples = try (10...17).map { number in
            let name = String(format: "%05d_000", number)
            return try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: name, withExtension: "heic")))
        }
        let photos = (0..<72).map { Photo(assetLocalIdentifier: nil, imageData: samples[$0 % samples.count]) }
        photos.forEach { container.mainContext.insert($0) }
        try container.mainContext.save()
        let host = UIHostingController(rootView: TabView(selection: .constant(MainTab.photos)) {
            Color.clear.mainTabItem(.films)
            NavigationStack { GalleryView(isRevealed: false) }.mainTabItem(.photos)
        }
        .keepTabBarExpanded().galleryViewerHost().defaultAppStorage(defaults)
        .preferredColorScheme(.light).modelContainer(container))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
            defaults.removePersistentDomain(forName: suite)
            photos.forEach { ImageLoader.shared.removeDiskCache(for: $0.id) }
        }
        try await waitUntil {
            (self.grid(in: host.view)?.visibleCells as? [PhotoCell])?.contains { $0.transitionImage != nil } == true
        }
        let grid = try XCTUnwrap(grid(in: host.view))
        XCTAssertFalse(grid.showsVerticalScrollIndicator)
        XCTAssertFalse(grid.showsHorizontalScrollIndicator)
        let layout = try XCTUnwrap(grid.collectionViewLayout as? SquareGridLayout)
        let path = IndexPath(item: 29, section: 0)
        grid.scrollToItem(at: path, at: .centeredVertically, animated: false)
        try await waitUntil { self.visibleThumbnailsAreLoaded(in: grid) }
        let cell = try XCTUnwrap(grid.cellForItem(at: path) as? PhotoCell)
        XCTAssertTrue(cell.accessibilityCustomActions?.isEmpty == false)
        let coordinator = try XCTUnwrap(grid.delegate as? PhotoGridView.Coordinator)
        let scale = layout.tileSide
        let initialColumns = layout.columns
        let expectedColumns = try XCTUnwrap(SquareGridLayout.zoomStops.last { $0 < initialColumns })
        let desiredSide = layout.geometry(for: expectedColumns).side
        let pinch = SimulatedPinch()
        pinch.viewportPoint = CGPoint(x: cell.frame.midX - grid.bounds.minX, y: cell.frame.midY - grid.bounds.minY)
        capture("gallery-before-zoom", in: host.view)
        pinch.phase = .began
        coordinator.zoom.pinchChanged(pinch)
        pinch.phase = .changed
        pinch.scale = (scale + (desiredSide - scale) * 0.65) / scale
        coordinator.zoom.pinchChanged(pinch)
        let overlay = try XCTUnwrap(grid.subviews.compactMap { $0 as? PhotoGridZoomOverlay }.first)
        // The preview must stay beneath UIKit's scroll chrome for the whole transition.
        XCTAssertEqual(overlay.layer.zPosition, 0)
        XCTAssertTrue(grid.subviews.first === overlay)
        XCTAssertTrue(cell.contentView.isHidden)
        capture("gallery-during-zoom", in: host.view)
        pinch.phase = .ended
        coordinator.zoom.pinchChanged(pinch)
        XCTAssertEqual(defaults.integer(forKey: "gallery.density"), 0)
        try await waitUntil {
            layout.columns == expectedColumns && self.visibleThumbnailsAreLoaded(in: grid)
                && defaults.integer(forKey: "gallery.density") == expectedColumns
        }
        XCTAssertFalse(coordinator.zoom.isPresentingOverlay)
        XCTAssertEqual((grid.cellForItem(at: path) as? PhotoCell)?.contentView.isHidden, false)
        XCTAssertEqual(defaults.integer(forKey: "gallery.density"), expectedColumns)
        XCTAssertGreaterThan(layout.tileSide, scale)
        XCTAssertNotNil((grid.cellForItem(at: path) as? PhotoCell)?.transitionImage)
        capture("gallery-after-zoom", in: host.view)

        let enlarged = try XCTUnwrap(grid.cellForItem(at: path))
        pinch.viewportPoint = CGPoint(x: enlarged.frame.midX - grid.bounds.minX, y: enlarged.frame.midY - grid.bounds.minY)
        pinch.phase = .began
        pinch.scale = 1
        coordinator.zoom.pinchChanged(pinch)
        pinch.phase = .changed
        pinch.scale = (desiredSide + (scale - desiredSide) * 0.65) / desiredSide
        coordinator.zoom.pinchChanged(pinch)
        capture("gallery-during-zoom-out", in: host.view)
        pinch.phase = .ended
        coordinator.zoom.pinchChanged(pinch)
        coordinator.zoom.completeImmediately()
        coordinator.setActive(false, in: grid)
        coordinator.syncPreferredColumns(expectedColumns)
        XCTAssertEqual(layout.columns, initialColumns, "A pending save must not revert the grid when it is covered")
        try await waitUntil { defaults.integer(forKey: "gallery.density") == initialColumns }
        coordinator.setActive(true, in: grid)
        try await waitUntil { self.visibleThumbnailsAreLoaded(in: grid) }
        XCTAssertFalse(coordinator.zoom.isPresentingOverlay)
    }

    func testOverviewDensitiesRenderWithRowBandsInsteadOfPerTileCells() throws {
        let photos = (0..<1_445).map { _ in Photo(assetLocalIdentifier: nil, imageData: nil) }
        let catalog = PhotoGalleryCatalog(photos)
        var preferredColumns = 30
        let parent = PhotoGridView(catalog: catalog, defaultColumns: 3,
            zoomColumns: Binding(get: { preferredColumns }, set: { preferredColumns = $0 }),
            isSelecting: .constant(false), selectedPhotos: .constant([]), onOpen: { _ in })
        let coordinator = parent.makeCoordinator()
        let layout = SquareGridLayout(columns: 30)
        let grid = PhotoGridCollectionView(frame: CGRect(x: 0, y: 0, width: 440, height: 956),
                                           collectionViewLayout: layout)
        grid.register(PhotoCell.self, forCellWithReuseIdentifier: PhotoCell.reuseID)
        grid.delegate = coordinator
        coordinator.installZoom(in: grid, layout: layout)
        defer {
            coordinator.zoom.uninstall()
            coordinator.tearDownOverview(in: grid)
        }
        coordinator.makeDataSource(for: grid)
        coordinator.apply(catalog, animating: false)
        grid.layoutIfNeeded()

        for columns in [30, 15] {
            layout.update(columns: columns, around: nil)
            grid.layoutIfNeeded()
            XCTAssertTrue(grid.visibleCells.isEmpty, "Overview density \(columns) must not materialize per-tile cells")
            XCTAssertGreaterThan(grid.overviewCanvas.mountedBandCount, 0)
            XCTAssertLessThanOrEqual(grid.overviewCanvas.mountedBandCount, 18)
            let sampleIndex = IndexPath(item: 420, section: 0)
            let frame = try XCTUnwrap(layout.layoutAttributesForItem(at: sampleIndex)?.frame)
            XCTAssertEqual(grid.indexPathForItem(at: CGPoint(x: frame.midX, y: frame.midY)), sampleIndex)
        }
    }

    func testZoomOverlayUsesNoOffscreenLayerMasksAndBoundsOverviewLayers() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 956)
        let grid = PhotoGridGeometry(width: viewport.width, columns: 30, count: 1_445, displayScale: 3)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let images = Dictionary(uniqueKeysWithValues: (0..<grid.count).map { ($0, image) })
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: grid, editing: false, insets: .zero,
            basePixels: 160, baseImages: images, source: { _ in nil })
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 720, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 220, y: 478))

        let stops = SquareGridLayout.zoomStops
        for pair in zip(stops, stops.dropFirst()) {
            let s0 = PhotoGridGeometry(width: viewport.width, columns: pair.0, count: grid.count, displayScale: 3).side
            let s1 = PhotoGridGeometry(width: viewport.width, columns: pair.1, count: grid.count, displayScale: 3).side
            overlay.show(side: (s0 + s1) * 0.5, anchor: anchor, leadingSlots: [:])
            let canvas = try XCTUnwrap(overlay.subviews.first)
            let underlay = try XCTUnwrap(canvas.subviews.first)
            XCTAssertNil(underlay.layer.mask, "Underlay must not attach offscreen CAShapeLayer masks")
            XCTAssertNil(underlay.subviews.first?.layer.mask, "Backdrop clip must not attach offscreen CAShapeLayer masks")
            if pair.0 >= 15 && pair.1 >= 15 {
                let totalSublayers = (underlay.subviews.dropFirst() + canvas.subviews.dropFirst())
                    .reduce(0) { $0 + ($1.layer.sublayers?.count ?? 0) + $1.subviews.count }
                XCTAssertLessThanOrEqual(totalSublayers, 32,
                    "15↔30 zoom must use bounded row-band layers instead of thousands of tile views")
            }
        }
    }

    func testOverviewBandLeavesEmptyLeadingSlotsTransparentAndDimsSelectedTile() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 240)
        let geometry = PhotoGridGeometry(width: viewport.width, columns: 15, count: 40,
                                         leadingSlots: 3, displayScale: 3)
        let white = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let source = PhotoGridBandSource(
            assetIDAt: { _ in nil },
            photoIDAt: { _ in nil },
            photoAt: { _ in nil },
            isSelectedAt: { $0 == 0 },
            overrideImageAt: { _ in white },
            isEditing: true,
            hasSelection: true
        )
        let host = UIView(frame: viewport)
        host.backgroundColor = UIColor(red: 0.1, green: 0.25, blue: 0.4, alpha: 1)
        let bandCanvas = PhotoGridBandCanvas(fillsMissingPlaceholders: true)
        bandCanvas.frame = viewport
        bandCanvas.configure(geometry: geometry, source: source)
        bandCanvas.updateLayout(viewport: viewport)
        host.addSubview(bandCanvas)

        let pageColor = try pixel(in: host, at: CGPoint(x: 5, y: 5))
        let emptySlot = geometry.frame(at: PhotoGridGeometry.Slot(row: 0, column: 1))
        XCTAssertEqual(try pixel(in: host, at: CGPoint(x: emptySlot.midX, y: emptySlot.midY)), pageColor)

        let selectedTile = geometry.frame(for: 0)
        let unselectedTile = geometry.frame(for: 1)
        let selectedPx = try pixel(in: host, at: CGPoint(x: selectedTile.minX + 4, y: selectedTile.minY + 4))
        let unselectedPx = try pixel(in: host, at: CGPoint(x: unselectedTile.midX, y: unselectedTile.midY))
        XCTAssertGreaterThan(unselectedPx[0], 240)
        XCTAssertLessThan(selectedPx[0], 180)
        XCTAssertGreaterThan(selectedPx[0], 120)
    }

    func testSeedZoomThumbnailRecordsPixelDimensionsToAvoidRedundantReloads() throws {
        let cell = PhotoCell(frame: CGRect(x: 0, y: 0, width: 80, height: 80))
        let photo = Photo(assetLocalIdentifier: nil, imageData: nil)
        cell.configure(photo: photo, editing: false, maxPixel: 48, isActive: false)
        let image48 = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48),
                                              format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        }
        cell.seedZoomThumbnail(image48)
        XCTAssertTrue(cell.transitionImage === image48)
        cell.resumeLoading()
        XCTAssertTrue(cell.transitionImage === image48)
    }

    func testHostedGalleryKeepsTopEdgeBlurAtDensestOverview() async throws {
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let stripe = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 24))
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 12, y: 0, width: 12, height: 24))
        }
        func rowStats(in window: UIWindow, y: CGFloat, maxX: CGFloat) throws -> (contrast: Int, meanLuma: Double) {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let snapshot = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let cg = try XCTUnwrap(snapshot.cgImage)
            let row = min(cg.height - 1, max(0, Int(y)))
            let width = min(cg.width, max(1, Int(maxX)))
            var bytes = [UInt8](repeating: 0, count: cg.width * 4)
            let ctx = try XCTUnwrap(CGContext(data: &bytes, width: cg.width, height: 1, bitsPerComponent: 8,
                bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(cg, in: CGRect(x: 0, y: -(cg.height - 1 - row), width: cg.width, height: cg.height))
            var minLuma = 255
            var maxLuma = 0
            var total = 0
            let start = width / 3
            let end = width * 2 / 3
            // Sample the center region between the title text and toolbar buttons.
            for x in start..<end {
                let luma = Int(bytes[x * 4])
                if luma < minLuma { minLuma = luma }
                if luma > maxLuma { maxLuma = luma }
                total += luma
            }
            return (maxLuma - minLuma, Double(total) / Double(max(1, end - start)))
        }

        // 1. Cold start at 30 columns and round-trip 30 -> 5 -> 30 must keep overview bands at zPosition == 0
        //    beneath UIKit's topEdgeEffect (matching PhotoCell luminance without bright scrim bypass).
        let container = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let suite = "gallery-blur-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(30, forKey: "gallery.density")
        for _ in 0..<840 { container.mainContext.insert(Photo(assetLocalIdentifier: nil, imageData: nil)) }
        try container.mainContext.save()
        let root = UIHostingController(rootView: TabView(selection: .constant(MainTab.photos)) {
            Color.clear.mainTabItem(.films)
            NavigationStack { GalleryView(isRevealed: false) }.mainTabItem(.photos)
        }.keepTabBarExpanded().galleryViewerHost().defaultAppStorage(defaults)
            .preferredColorScheme(.dark).modelContainer(container))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            defaults.removePersistentDomain(forName: suite)
        }
        try await waitUntil {
            (self.grid(in: root.view) as? PhotoGridCollectionView)?.overviewCanvas.mountedBandCount ?? 0 > 0
        }
        let grid = try XCTUnwrap(grid(in: root.view) as? PhotoGridCollectionView)
        let layout = try XCTUnwrap(grid.collectionViewLayout as? SquareGridLayout)
        let coordinator = try XCTUnwrap(grid.delegate as? PhotoGridView.Coordinator)
        XCTAssertEqual(grid.overviewCanvas.layer.zPosition, 0)
        grid.overviewCanvas.seedAllVisible(with: stripe)
        let coldStats = try rowStats(in: window, y: 20, maxX: grid.bounds.width)
        let bodyStats = try rowStats(in: window, y: 200, maxX: grid.bounds.width)

        // Ensure keepBackingViewsBelowScrollChrome does not trigger a layoutSubviews loop.
        let passesBefore = grid.layoutPassCount
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertLessThan(grid.layoutPassCount - passesBefore, 4)

        // Capture luminance during zoom overlay (zPosition == 0) to assert zero brightness jump.
        let pinchCheck = SimulatedPinch()
        pinchCheck.viewportPoint = CGPoint(x: grid.bounds.midX, y: grid.bounds.midY)
        pinchCheck.phase = .began; pinchCheck.scale = 1; coordinator.zoom.pinchChanged(pinchCheck)
        let overlayStats = try rowStats(in: window, y: 20, maxX: grid.bounds.width)
        coordinator.zoom.completeImmediately()

        // Round-trip 30 -> 5 -> 30 (reorders UICollectionView subviews with PhotoCells).
        layout.update(columns: 5, around: nil)
        grid.layoutIfNeeded()
        layout.update(columns: 30, around: nil)
        grid.contentOffset.y = -grid.adjustedContentInset.top
        grid.layoutIfNeeded()
        grid.overviewCanvas.seedAllVisible(with: stripe)
        let roundTripStats = try rowStats(in: window, y: 20, maxX: grid.bounds.width)

        // Compare against native PhotoCell reference luminance.
        layout.usesOverviewBands = false
        layout.invalidateLayout()
        grid.layoutIfNeeded()
        for case let cell as PhotoCell in grid.visibleCells { cell.seedZoomThumbnail(stripe) }
        let cellStats = try rowStats(in: window, y: 20, maxX: grid.bounds.width)

        if #available(iOS 26.0, *) {
            XCTAssertGreaterThan(bodyStats.contrast, 200)
            XCTAssertLessThan(coldStats.contrast, bodyStats.contrast - 80,
                              "Top scroll edge effect must soften overview bands on cold start")
            XCTAssertLessThan(roundTripStats.contrast, bodyStats.contrast - 80,
                              "Top scroll edge effect must soften overview bands after 30->5->30")
            XCTAssertEqual(coldStats.meanLuma, cellStats.meanLuma, accuracy: 6,
                           "Resting overview header luminance must match native PhotoCell topEdgeEffect")
            XCTAssertEqual(roundTripStats.meanLuma, cellStats.meanLuma, accuracy: 6)
            XCTAssertEqual(coldStats.meanLuma, overlayStats.meanLuma, accuracy: 6,
                           "Header must not flash brighter/darker when entering or leaving zoom overlay")
        }

        // A short library leaves the area above its first row clear, even after a warm pinch.
        let shortContainer = try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let shortSuite = "gallery-blur-short-\(UUID())"
        let shortDefaults = try XCTUnwrap(UserDefaults(suiteName: shortSuite))
        shortDefaults.set(30, forKey: "gallery.density")
        let sampleData = try XCTUnwrap(stripe.jpegData(compressionQuality: 0.9))
        let shortPhotos = (0..<60).map { _ in Photo(assetLocalIdentifier: nil, imageData: sampleData) }
        shortPhotos.forEach { shortContainer.mainContext.insert($0) }
        try shortContainer.mainContext.save()
        let shortRoot = UIHostingController(rootView: TabView(selection: .constant(MainTab.photos)) {
            Color.clear.mainTabItem(.films)
            NavigationStack { GalleryView(isRevealed: false) }.mainTabItem(.photos)
        }.keepTabBarExpanded().galleryViewerHost().defaultAppStorage(shortDefaults)
            .preferredColorScheme(.dark).modelContainer(shortContainer))
        window.rootViewController = shortRoot
        defer {
            shortDefaults.removePersistentDomain(forName: shortSuite)
            shortPhotos.forEach { ImageLoader.shared.removeDiskCache(for: $0.id) }
        }
        try await waitUntil {
            guard let g = self.grid(in: shortRoot.view) as? PhotoGridCollectionView else { return false }
            return g.overviewCanvas.mountedBandCount > 0 && !g.overviewCanvas.hasMissingVisibleThumbnails()
        }
        let shortGrid = try XCTUnwrap(self.grid(in: shortRoot.view) as? PhotoGridCollectionView)
        let shortLayout = try XCTUnwrap(shortGrid.collectionViewLayout as? SquareGridLayout)
        let shortCoord = try XCTUnwrap(shortGrid.delegate as? PhotoGridView.Coordinator)
        shortLayout.update(columns: 5, around: nil)
        shortGrid.layoutIfNeeded()
        try await waitUntil { self.visibleThumbnailsAreLoaded(in: shortGrid) }
        let pinch = SimulatedPinch()
        pinch.viewportPoint = CGPoint(x: shortGrid.bounds.midX, y: shortGrid.bounds.midY)
        pinch.phase = .began; pinch.scale = 1; shortCoord.zoom.pinchChanged(pinch)
        pinch.phase = .changed; pinch.scale = 0.05; shortCoord.zoom.pinchChanged(pinch)
        try await Task.sleep(for: .milliseconds(200))
        pinch.phase = .ended; shortCoord.zoom.pinchChanged(pinch)
        try await waitUntil { !shortCoord.zoom.isZooming && shortLayout.columns == 30 }
        XCTAssertGreaterThan(shortGrid.adjustedContentInset.top, 0)
        XCTAssertFalse(shortGrid.subviews.contains { $0 is UIImageView })
        capture("short-gallery-after-pinch", in: shortRoot.view)
    }

    func testZoomBackdropHidesEmptyLeadingAndTrailingSlotsOnPartialRows() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 956)
        // 1,446 photos at 30 columns -> row 48 has 6 tiles (cols 0..5) and 24 empty trailing slots (cols 6..29).
        let grid = PhotoGridGeometry(width: viewport.width, columns: 30, count: 1_446,
                                     leadingSlots: 4, displayScale: 3)
        let orange = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor(red: 0.9, green: 0.45, blue: 0.15, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: grid, editing: false, insets: .zero,
            basePixels: 48, baseImages: [0: orange], source: { _ in nil })
        overlay.backgroundColor = UIColor(red: 0.05, green: 0.07, blue: 0.1, alpha: 1)
        let pageColor = try pixel(in: overlay, at: CGPoint(x: 20, y: viewport.height - 20))
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 0, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 70, y: 7))

        overlay.show(side: grid.side, anchor: anchor, leadingSlots: [30: 4])
        let leadingEmpty = grid.frame(at: PhotoGridGeometry.Slot(row: 0, column: 1))
        XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: leadingEmpty.midX, y: leadingEmpty.midY)), pageColor)
        let lastTile = grid.frame(for: grid.count - 1)
        let lastSlot = grid.slot(for: grid.count - 1)
        let trailingEmpty = grid.frame(at: PhotoGridGeometry.Slot(row: lastSlot.row, column: 28))
        try assertPainted(overlay, at: CGPoint(x: lastTile.midX, y: lastTile.midY))
        XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: trailingEmpty.midX, y: trailingEmpty.midY)), pageColor)

        // Handoff backdrop must also hide trailing/leading empty slots.
        let detached = try XCTUnwrap(overlay.detachBackdrop(in: viewport, geometry: grid, insets: .zero))
        let page = UIView(frame: viewport)
        page.backgroundColor = overlay.backgroundColor
        page.addSubview(detached)
        try assertPainted(page, at: CGPoint(x: lastTile.midX, y: lastTile.midY))
        XCTAssertEqual(try pixel(in: page, at: CGPoint(x: leadingEmpty.midX, y: leadingEmpty.midY)), pageColor)
        XCTAssertEqual(try pixel(in: page, at: CGPoint(x: trailingEmpty.midX, y: trailingEmpty.midY)), pageColor)

        // When all visible overview bands are already loaded, backdropClip is hidden completely.
        let bandCanvas = PhotoGridBandCanvas(fillsMissingPlaceholders: false)
        let fullSource = PhotoGridBandSource(
            assetIDAt: { _ in nil }, photoIDAt: { _ in nil }, photoAt: { _ in nil },
            isSelectedAt: { _ in false }, overrideImageAt: { _ in orange },
            isEditing: false, hasSelection: false
        )
        bandCanvas.configure(geometry: grid, source: fullSource)
        bandCanvas.updateLayout(viewport: viewport)
        bandCanvas.seedAllVisible(with: orange)
        let transfer = try XCTUnwrap(bandCanvas.exportTransfer())
        let warmOverlay = PhotoGridZoomOverlay(frame: viewport, grid: grid, editing: false, insets: .zero,
            basePixels: 48, baseImages: [:], initialBands: [30: transfer], source: { _ in nil })
        warmOverlay.show(side: grid.side, anchor: anchor, leadingSlots: [30: 4])
        let warmBackdrop = try XCTUnwrap(warmOverlay.subviews.first?.subviews.first?.subviews.first)
        XCTAssertTrue(warmBackdrop.isHidden)
    }

    func testOverviewThumbnailDiskCacheRoundTripInvalidationAndPrune() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("overview-disk-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = OverviewThumbnailDiskCache(directory: dir)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48), format: format).image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
        }
        let liveID = "ASSET-LIVE/L0/001"
        let orphanID = "ASSET-ORPHAN/L0/002"
        let staleID = "ASSET-STALE/L0/003"

        cache.save(sample, id: liveID, bucket: 48)
        cache.save(sample, id: liveID, bucket: 96)
        cache.save(sample, id: liveID, bucket: 160) // unsupported bucket ignored
        cache.save(sample, id: orphanID, bucket: 48)
        cache.save(sample, id: staleID, bucket: 48, isCurrent: { false })
        cache.flushForTesting()

        XCTAssertTrue(cache.contains(id: liveID, bucket: 48))
        XCTAssertTrue(cache.contains(id: liveID, bucket: 96))
        XCTAssertFalse(cache.contains(id: liveID, bucket: 160))
        XCTAssertNotNil(cache.load(id: liveID, bucket: 48))
        XCTAssertFalse(cache.contains(id: staleID, bucket: 48))

        let pruned = cache.prune(keepingIDs: [liveID])
        XCTAssertEqual(pruned, 1)
        XCTAssertTrue(cache.contains(id: liveID, bucket: 48))
        XCTAssertFalse(cache.contains(id: orphanID, bucket: 48))

        cache.remove(id: liveID)
        cache.flushForTesting()
        XCTAssertFalse(cache.contains(id: liveID, bucket: 48))
        XCTAssertFalse(cache.contains(id: liveID, bucket: 96))
    }

    func testPinchRubberBandingTracksInsideRangeAndResistsPastExtremes() {
        let minSide: CGFloat = 14
        let maxSide: CGFloat = 440
        for value in [CGFloat(14), 29.3, 87.2, 145.7, 440] {
            XCTAssertEqual(PhotoGridZoom.rubberBandedSide(value, minSide: minSide, maxSide: maxSide),
                           value, accuracy: 0.0001)
        }
        let over1 = PhotoGridZoom.rubberBandedSide(600, minSide: minSide, maxSide: maxSide)
        let over2 = PhotoGridZoom.rubberBandedSide(5_000, minSide: minSide, maxSide: maxSide)
        XCTAssertGreaterThan(over1, maxSide)
        XCTAssertGreaterThan(over2, over1)
        XCTAssertLessThan(over2, maxSide * 1.18)

        let under1 = PhotoGridZoom.rubberBandedSide(10, minSide: minSide, maxSide: maxSide)
        let under2 = PhotoGridZoom.rubberBandedSide(0.5, minSide: minSide, maxSide: maxSide)
        XCTAssertLessThan(under1, minSide)
        XCTAssertLessThan(under2, under1)
        XCTAssertGreaterThan(under2, minSide / 1.16)
    }

    func testColdPinchBackdropClipsLowerWingsAndRubberBandMargins() throws {
        let viewport = CGRect(x: 0, y: 0, width: 440, height: 956)
        let dense = PhotoGridGeometry(width: viewport.width, columns: 30, count: 1_446, displayScale: 3)
        let sparse = PhotoGridGeometry(width: viewport.width, columns: 15, count: 1_446, displayScale: 3)
        let orange = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor(red: 0.9, green: 0.45, blue: 0.15, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: dense, editing: false, insets: .zero,
            basePixels: 48, baseImages: [0: orange], source: { _ in nil })
        overlay.backgroundColor = UIColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 1)
        let pageColor = try pixel(in: overlay, at: CGPoint(x: 20, y: viewport.height - 20))
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 15, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 220, y: 10))

        // Mid-pinch between 15 and 30 cols: centered 15-col frame extends below 30-col bottom.
        let midSide = dense.side + (sparse.side - dense.side) * 0.25
        overlay.show(side: midSide, anchor: anchor, leadingSlots: [:])
        let denseFrame = PhotoGridZoomFrame(geometry: dense, side: midSide, anchor: anchor,
                                            viewport: viewport, insets: .zero)
        let belowDenseY = min(viewport.height - 10, denseFrame.origin.y + dense.height * denseFrame.scale + 20)
        if belowDenseY < viewport.height - 5 {
            XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: 8, y: belowDenseY)), pageColor)
            XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: viewport.width - 8, y: belowDenseY)), pageColor)
            try assertPainted(overlay, at: CGPoint(x: viewport.midX, y: belowDenseY))
        }

        // Rubber-banded past 30 columns: side < dense.side shrinks width inward; side margins keep pageColor.
        overlay.show(side: dense.side * 0.88, anchor: anchor, leadingSlots: [:])
        XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: 4, y: 200)), pageColor)
        XCTAssertEqual(try pixel(in: overlay, at: CGPoint(x: viewport.width - 4, y: 200)), pageColor)
        try assertPainted(overlay, at: CGPoint(x: viewport.midX, y: 200))
    }

    func testTopAlignedPinchRevealsTopEffectAsPhotosSlideUnderHeader() throws {
        let insetTop: CGFloat = 100
        let viewport = CGRect(x: 0, y: -insetTop, width: 440, height: 956)
        let browsing = PhotoGridGeometry(width: viewport.width, columns: 5, count: 1_446, displayScale: 3)
        let overview = PhotoGridGeometry(width: viewport.width, columns: 15, count: 1_446, displayScale: 3)
        let overlay = PhotoGridZoomOverlay(frame: viewport, grid: browsing, editing: false,
            insets: UIEdgeInsets(top: insetTop, left: 0, bottom: 20, right: 0),
            basePixels: 160, baseImages: [:], source: { _ in nil })
        let anchor = SquareGridLayout.Anchor(indexPath: IndexPath(item: 2, section: 0),
            tilePoint: CGPoint(x: 0.5, y: 0.5), viewportPoint: CGPoint(x: 220, y: insetTop + browsing.side / 2))

        overlay.show(side: browsing.side, anchor: anchor, leadingSlots: [:])
        XCTAssertNil(overlay.subviews.compactMap { $0 as? UIVisualEffectView }.first(where: { !$0.isHidden }))

        overlay.show(side: overview.side, anchor: anchor, leadingSlots: [:])
        let effect = try XCTUnwrap(overlay.subviews.compactMap { $0 as? UIVisualEffectView }.first)
        XCTAssertFalse(effect.isHidden)
        XCTAssertGreaterThan(effect.layer.mask?.opacity ?? 0, 0.9)

        overlay.show(side: browsing.side, anchor: anchor, leadingSlots: [:])
        XCTAssertTrue(effect.isHidden)
    }

    private func grid(in view: UIView) -> UICollectionView? {
        if let grid = view as? UICollectionView, grid.accessibilityIdentifier == "gallery.grid" { return grid }
        return view.subviews.lazy.compactMap { self.grid(in: $0) }.first
    }

    private func visibleThumbnailsAreLoaded(in grid: UICollectionView) -> Bool {
        let cells = grid.visibleCells.compactMap { $0 as? PhotoCell }
        return !cells.isEmpty && cells.allSatisfy { $0.transitionImage != nil }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(predicate())
    }

    private func capture(_ name: String, in view: UIView) {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
private final class SimulatedPinch: UIPinchGestureRecognizer {
    var phase: UIGestureRecognizer.State = .possible
    var viewportPoint = CGPoint(x: 155, y: 245)
    override var state: UIGestureRecognizer.State {
        get { phase }
        set { phase = newValue }
    }
    override var numberOfTouches: Int { 2 }

    override func location(in view: UIView?) -> CGPoint {
        let origin = view?.bounds.origin ?? .zero
        return CGPoint(x: viewportPoint.x + origin.x, y: viewportPoint.y + origin.y)
    }
}
